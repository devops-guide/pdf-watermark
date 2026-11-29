///|
#derive(FromJson, ToJson)
pub(all) struct ApplyWatermarkRequest {
  watermark_type : String?
  text : String?
  image_path : String?
  font_size : Double?
  style : String?
  opacity : Double?
  rotate : Double?
  page_range : String?
  color_hex : String?
  margin_right : Double?
  margin_bottom : Double?
  scale : Double?
  scale_to_fit : Bool?
}

///|
#derive(FromJson, ToJson)
pub(all) struct ApplyWatermarkReply {
  output_path : String
  pages_count : Int32
}

///|
pub fn parse_colour_from_hex(hex_opt : String?) -> @colour.PdfContentColour {
  match hex_opt {
    Some(hex) => {
      let trimmed = hex.trim()
      let s = if trimmed.has_prefix("#") { trimmed[1:] } else { trimmed }
      if s.length() == 6 {
        let r = hex_pair_to_double(s[0:2])
        let g = hex_pair_to_double(s[2:4])
        let b = hex_pair_to_double(s[4:6])
        @colour.PdfContentColour::PdfContentRGB(r, g, b)
      } else {
        @colour.PdfContentColour::PdfContentRGB(0.8, 0.8, 0.8)
      }
    }
    None => @colour.PdfContentColour::PdfContentRGB(0.8, 0.8, 0.8)
  }
}

///|
fn hex_pair_to_double(s : StringView) -> Double {
  let mut val = 0
  for ch in s {
    let code = ch.to_int()
    let digit = if code >= 48 && code <= 57 {
      code - 48
    } else if code >= 65 && code <= 70 {
      code - 55
    } else if code >= 97 && code <= 102 {
      code - 87
    } else {
      0
    }
    val = val * 16 + digit
  }
  val.to_double() / 255.0
}

///|
fn get_visible_page_bounds(
  doc : @pdflite.PdfDocument,
  page : @page.PdfPage,
) -> (@geometry.PdfRectangle, Double, Double, Int32) raise @core.PdfError {
  let box_obj = match
    doc.lookup_direct(@core.pdf_name_of_bytes(b"/CropBox"), page.rest) {
    Some(crop) => crop
    None => page.mediabox
  }
  let bounds = doc.parse_rectangle(box_obj)
  let raw_w = bounds.max_x - bounds.min_x
  let raw_h = bounds.max_y - bounds.min_y
  let rot_deg = @page.pdf_page_int_of_rotation(page.rotate)
  if rot_deg == 90 || rot_deg == 270 {
    (bounds, raw_h, raw_w, rot_deg)
  } else {
    (bounds, raw_w, raw_h, rot_deg)
  }
}

///|
/// Read the visible width and height (in PDF points) of the first page of a PDF.
pub async fn read_pdf_first_page_size(path : String) -> (Double?, Double?) {
  let doc = @pdf_io.pdf_read_document_from_file(path) catch {
    _ => return (None, None)
  }
  let pages = doc.pages_of_pagetree()
  if pages.length() == 0 {
    return (None, None)
  }
  let (_, vis_w, vis_h, _) = get_visible_page_bounds(doc, pages[0]) catch {
    _ => return (None, None)
  }
  (Some(vis_w), Some(vis_h))
}

///|
fn map_visual_point_to_pdf(
  bounds : @geometry.PdfRectangle,
  rot_deg : Int32,
  vis_x : Double,
  vis_y : Double,
  stamp_angle_deg : Double,
) -> (Double, Double, Double) {
  match rot_deg {
    90 => (bounds.max_x - vis_y, bounds.min_y + vis_x, stamp_angle_deg + 90.0)
    180 => (bounds.max_x - vis_x, bounds.max_y - vis_y, stamp_angle_deg + 180.0)
    270 => (bounds.min_x + vis_y, bounds.max_y - vis_x, stamp_angle_deg - 90.0)
    _ => (bounds.min_x + vis_x, bounds.min_y + vis_y, stamp_angle_deg)
  }
}

///|
fn build_line_text_ops(
  font : @pdflite.PdfFont?,
  fontpack : @pdflite.PdfFontPack?,
  unique_fontname : @core.PdfName,
  unique_fontnames : ArrayView[@core.PdfName],
  font_size : Double,
  line : String,
) -> Array[@content.PdfContentOp] raise @core.PdfError {
  match fontpack {
    Some(pack) => {
      let codepoints = @pdflite.pdf_codepoints_of_utf8(@utf8.encode(line))
      let triples : Array[(Int32, Int32, @pdflite.PdfFont)] = Array(
        capacity=codepoints.length(),
      )
      for cp in codepoints {
        match pack.get_char(cp) {
          Some(triple) => triples.push(triple)
          None => ()
        }
      }
      let ops : Array[@content.PdfContentOp] = []
      for run in @pdflite.pdf_fontpack_collate_runs(triples) {
        guard run.length() > 0 else { continue }
        let font_index = run[0].1
        if font_index >= 0 && font_index < unique_fontnames.length() {
          let bytes = Array::make(run.length(), b'\x00')
          for idx, triple in run {
            bytes[idx] = @core.pdf_byte_of_int(triple.0)
          }
          ops.push(Op_Tf(unique_fontnames[font_index], font_size))
          ops.push(Op_Tj(Bytes::from_array(bytes)))
        }
      }
      ops
    }
    None =>
      match font {
        Some(f) => {
          let text_bytes = @pdflite.pdf_addtext_charcodes_of_utf8(f, line)
          [Op_Tf(unique_fontname, font_size), Op_Tj(text_bytes)]
        }
        None => []
      }
  }
}

///|
async fn apply_text_watermark_pages(
  doc : @pdflite.PdfDocument,
  page_numbers : ArrayView[Int32],
  options : ApplyWatermarkRequest,
) -> @pdflite.PdfDocument {
  if page_numbers.length() == 0 {
    return doc
  }
  let raw_text = options.text.unwrap_or("WATERMARK")
  let normalized = normalize_watermark_text(raw_text)
  let lines = @pdflite.pdf_addtext_split_at_newline(normalized)
  let font_size = @cmp.maximum(1.0, options.font_size.unwrap_or(48.0))
  let opacity = @cmp.maximum(
    0.0,
    @cmp.minimum(1.0, options.opacity.unwrap_or(0.4)),
  )
  let colour = parse_colour_from_hex(options.color_hex)
  let style_raw = options.style.unwrap_or("centered")
  let layout_style = if style_raw == "centered" { "centered" } else { "tiled" }
  let rotate_deg = if layout_style == "centered" {
    0.0
  } else {
    options.rotate.unwrap_or(-45.0)
  }
  let margin_right = @cmp.maximum(0.0, options.margin_right.unwrap_or(150.0))
  let margin_bottom = @cmp.maximum(0.0, options.margin_bottom.unwrap_or(150.0))

  let (font, fontpack, font_object, fontpack_font_objects) : (
    @pdflite.PdfFont?,
    @pdflite.PdfFontPack?,
    @syntax.PdfObject?,
    Array[Int32],
  ) = if needs_unicode_font(normalized) {
    let (pack, _) = embed_system_unicode_fontpack(doc, normalized)
    let objs : Array[Int32] = [ for f in pack.fonts => doc.write_font(f) ]
    (None, Some(pack), None, objs)
  } else {
    let font_data : @pdflite.PdfStandardFontData = {
      font: @pdflite.PdfHelvetica,
      encoding: @pdflite.PdfStandardEncoding,
    }
    let std_font : @pdflite.PdfFont = @pdflite.PdfFont::PdfFontStandard(
      font_data,
    )
    let obj : @syntax.PdfObject = PdfIndirect(doc.write_font(std_font))
    (Some(std_font), None, Some(obj), [])
  }

  let base_line_widths : Array[Double] = []
  let mut max_line_width = 0.0
  for line in lines {
    let w = match fontpack {
      Some(pack) =>
        @pdflite.pdf_addtext_width_of_fontpack(pack, font_size, line)
      None =>
        match font {
          Some(f) => {
            let bytes = @pdflite.pdf_addtext_charcodes_of_utf8(f, line)
            @pdflite.pdf_addtext_width_of_selected_font(f, font_size, bytes[:])
          }
          None => 0.0
        }
    }
    base_line_widths.push(w)
    if w > max_line_width {
      max_line_width = w
    }
  }
  let line_count = lines.length().to_double()
  let base_stamp_height = font_size + (line_count - 1.0) * (font_size * 1.25)

  let pages = doc.pages_of_pagetree()
  let selected = @core.pdf_number_set(page_numbers)
  let rewritten : Array[@page.PdfPage] = Array(capacity=pages.length())
  let stamp_marker = @core.pdf_name_of_bytes(b"/CPDFSTAMP")
  let pi = 3.141592653589793

  for index in 0..<pages.length() {
    let page_number = index + 1
    let page = pages[index]
    if !selected.contains(page_number) {
      rewritten.push(page)
      continue
    }
    let (bounds, vis_w, vis_h, rot_deg) = get_visible_page_bounds(doc, page)
    let layout = calculate_layout({
      style: layout_style,
      page_width: vis_w,
      page_height: vis_h,
      crop_x: 0.0,
      crop_y: 0.0,
      stamp_width: max_line_width,
      stamp_height: base_stamp_height,
      rotate: rotate_deg,
      margin_right,
      margin_bottom,
    })

    let eff_font_size = font_size * layout.scale
    let eff_line_step = eff_font_size * 1.25
    let (resources_with_alpha, extgstate_name) = doc.addtext_opacity_resources(
      page.resources,
      opacity,
    )
    let fontdict = doc.addtext_page_font_dictionary(page)
    let (unique_fontname, updated_fontdict, unique_fontnames) = @pdflite.pdf_addtext_allocate_font_names(
      fontdict, fontpack,
    )
    let final_resources = match fontpack {
      Some(_) =>
        @pdflite.pdf_addtext_install_fontpack_resources(
          resources_with_alpha,
          updated_fontdict,
          unique_fontnames,
          fontpack_font_objects[:],
        )
      None =>
        @pdflite.pdf_addtext_install_font_resource(
          resources_with_alpha, updated_fontdict, unique_fontname, font_object,
        )
    }

    let line_ops_list : Array[Array[@content.PdfContentOp]] = []
    for line in lines {
      line_ops_list.push(
        build_line_text_ops(
          font,
          fontpack,
          unique_fontname,
          unique_fontnames[:],
          eff_font_size,
          line,
        ),
      )
    }

    let page_ops : Array[@content.PdfContentOp] = []
    for stamp in layout.stamps {
      let (pdf_x, pdf_y, pdf_angle_deg) = map_visual_point_to_pdf(
        bounds,
        rot_deg,
        stamp.x,
        stamp.y,
        rotate_deg,
      )
      let rad = pdf_angle_deg * pi / 180.0
      let cm = @geometry.transform_matrix_of_transform([
        Translate(pdf_x, pdf_y),
        Rotate(@geometry.point2(0.0, 0.0), rad),
      ])
      page_ops.push(@content.pdf_content_begin_artifact())
      page_ops.push(Op_q)
      page_ops.push(Op_BMC(stamp_marker))
      page_ops.push(Op_cm(cm))
      page_ops.push(Op_BT)
      page_ops.push(Op_Tr(0))
      page_ops.push(@pdflite.pdf_addtext_colour_op(colour))
      page_ops.push(@pdflite.pdf_addtext_colour_op_stroke(colour))
      match extgstate_name {
        Some(gs) => page_ops.push(Op_gs(gs))
        None => ()
      }
      for line_idx in 0..<lines.length() {
        let line_w = base_line_widths[line_idx] * layout.scale
        let local_x = -line_w / 2.0
        let local_y = (
            (lines.length() - 1).to_double() / 2.0 - line_idx.to_double()
          ) *
          eff_line_step -
          eff_font_size * 0.35
        page_ops.push(Op_Tm(@geometry.transform_translate(local_x, local_y)))
        for op in line_ops_list[line_idx] {
          page_ops.push(op)
        }
      }
      page_ops.push(Op_ET)
      page_ops.push(Op_EMC)
      page_ops.push(Op_Q)
      page_ops.push(@content.pdf_content_end_artifact())
    }

    let updated_page = doc.postpend_operators(
      { ..page, resources: final_resources, },
      page_ops[:],
    )
    rewritten.push(updated_page)
  }
  doc.change_pages(rewritten, change_references=true)
}

///|
pub async fn apply_watermark_to_file(
  source_path : String,
  destination_path : String,
  options : ApplyWatermarkRequest,
) -> ApplyWatermarkReply {
  let doc = @pdf_io.pdf_read_document_from_file(source_path)
  let pages = doc.pages_of_pagetree()
  let total_pages = pages.length()

  let range_req : PageRangeRequest = {
    range_spec: options.page_range.unwrap_or("all"),
    total_pages,
  }
  let parsed = parse_page_range(range_req)
  let page_numbers : Array[Int32] = []
  for p in parsed.included {
    page_numbers.push(p)
  }

  let watermark_type = options.watermark_type.unwrap_or("text")
  let is_image = watermark_type == "image" ||
    (options.image_path is Some(p) && p.length() > 0 && options.text is None)

  let watermarked = if is_image {
    let img_path = options.image_path.unwrap_or("")
    let ext = @path.Path(img_path).extname().to_lower()
    let stamp_raw = if ext == ".pdf" {
      @pdf_io.pdf_read_document_from_file(img_path)
    } else {
      let bytes = @fs.read_binary(img_path)
      if ext == ".png" {
        @pdflite.pdf_image_document_of_png_data(bytes[:])
      } else {
        @pdflite.pdf_image_document_of_jpeg_data(bytes[:])
      }
    }

    let scale_to_fit = options.scale_to_fit.unwrap_or(false)
    let stamp_doc = if scale_to_fit {
      stamp_raw
    } else {
      let stamp_pages = stamp_raw.pages_of_pagetree()
      let stamp_rect = stamp_raw.parse_rectangle(stamp_pages[0].mediabox)
      let stamp_w = stamp_rect.max_x - stamp_rect.min_x

      let target_page_rect = doc.parse_rectangle(pages[0].mediabox)
      let target_page_w = target_page_rect.max_x - target_page_rect.min_x

      let scale_ratio = options.scale.unwrap_or(0.35)
      let target_w = target_page_w * scale_ratio
      let actual_scale = if stamp_w > 0.0 { target_w / stamp_w } else { 1.0 }

      if actual_scale > 0.0 && actual_scale != 1.0 {
        stamp_raw.scale_pages([1][:], [(actual_scale, actual_scale)][:])
      } else {
        stamp_raw
      }
    }

    let style_str = options.style.unwrap_or("bottom-right")
    let position = match style_str {
      "bottom-right" =>
        @geometry.PdfPosition::PdfPositionBottomRight(30.0, 30.0)
      "bottom-left" => @geometry.PdfPosition::PdfPositionBottomLeft(30.0, 30.0)
      "top-right" => @geometry.PdfPosition::PdfPositionTopRight(30.0, 30.0)
      "top-left" => @geometry.PdfPosition::PdfPositionTopLeft(30.0, 30.0)
      "diagonal" => @geometry.PdfPosition::PdfPositionDiagonal
      _ => @geometry.PdfPosition::PdfPositionCentre
    }
    doc.stamp_pages(page_numbers[:], stamp_doc, position~, scale_to_fit~)
  } else {
    apply_text_watermark_pages(doc, page_numbers[:], options)
  }

  @pdf_io.pdf_write_document_to_file(watermarked, destination_path)
  { output_path: destination_path, pages_count: total_pages, }
}
