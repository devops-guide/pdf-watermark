///|
priv suberror SystemFontError {
  NoSuitableUnicodeFont(String)
}

///|
impl Show for SystemFontError with fn output(self, logger) {
  match self {
    NoSuitableUnicodeFont(msg) => logger.write_string(msg)
  }
}

///|
/// Convert raw newline characters from multiline UI inputs into literal `\n`
/// markers expected by pdflite's add-text line splitter.
pub fn normalize_watermark_text(text : String) -> String {
  let bytes = @utf8.encode(text)
  let mut has_newline = false
  for b in bytes {
    if b == b'\n' || b == b'\r' {
      has_newline = true
      break
    }
  }
  if !has_newline {
    return text
  }
  let out : Array[Byte] = Array(capacity=bytes.length() + 8)
  for b in bytes {
    if b == b'\r' {
      continue
    } else if b == b'\n' {
      out.push(b'\\')
      out.push(b'n')
    } else {
      out.push(b)
    }
  }
  @utf8.decode_lossy(Bytes::from_array(out))
}

///|
/// Return true when `text` contains any non-ASCII codepoint that standard
/// single-byte Helvetica encoding cannot represent.
pub fn needs_unicode_font(text : String) -> Bool {
  for b in @utf8.encode(text) {
    if b.to_int() >= 0x80 {
      return true
    }
  }
  false
}

///|
/// Collect unique codepoints from `text` for TrueType subsetting.
/// Ensures at least one WinAnsi codepoint (space) is included so pdflite's
/// simple-font main subset is never empty.
pub fn collect_truetype_codepoints(text : String) -> Array[Int32] raise {
  let raw_bytes = @utf8.encode(text)
  let codepoints = @pdflite.pdf_codepoints_of_utf8(raw_bytes)
  let seen : Map[Int32, Bool] = Map([])
  let unique : Array[Int32] = []
  let mut has_winansi = false
  for cp in codepoints {
    if cp == 10 || cp == 13 {
      continue
    }
    if cp >= 32 && cp <= 126 {
      has_winansi = true
    }
    if !seen.contains(cp) {
      seen[cp] = true
      unique.push(cp)
    }
  }
  if !has_winansi {
    unique.push(32)
  }
  unique
}

///|
fn read_be_u16(data : BytesView, offset : Int32) -> Int32? {
  if offset < 0 || offset + 2 > data.length() {
    None
  } else {
    Some((data[offset].to_int() << 8) | data[offset + 1].to_int())
  }
}

///|
fn read_be_u32_as_int(data : BytesView, offset : Int32) -> Int32? {
  if offset < 0 || offset + 4 > data.length() {
    None
  } else {
    let b0 = data[offset].to_int()
    let b1 = data[offset + 1].to_int()
    let b2 = data[offset + 2].to_int()
    let b3 = data[offset + 3].to_int()
    if b0 >= 0x80 {
      None
    } else {
      Some((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
    }
  }
}

///|
fn write_be_u32(buf : Array[Byte], offset : Int32, value : Int32) -> Unit {
  buf[offset] = ((value >> 24) & 0xFF).to_byte()
  buf[offset + 1] = ((value >> 16) & 0xFF).to_byte()
  buf[offset + 2] = ((value >> 8) & 0xFF).to_byte()
  buf[offset + 3] = (value & 0xFF).to_byte()
}

///|
fn is_sfnt_truetype_header(data : BytesView, offset : Int32) -> Bool {
  if offset < 0 || offset + 4 > data.length() {
    return false
  }
  let b0 = data[offset].to_int()
  let b1 = data[offset + 1].to_int()
  let b2 = data[offset + 2].to_int()
  let b3 = data[offset + 3].to_int()
  // 0x00010000 or "true"
  (b0 == 0x00 && b1 == 0x01 && b2 == 0x00 && b3 == 0x00) ||
  (b0 == 0x74 && b1 == 0x72 && b2 == 0x75 && b3 == 0x65)
}

///|
fn is_ttc_header(data : BytesView) -> Bool {
  data.length() >= 12 &&
  data[0] == b't' &&
  data[1] == b't' &&
  data[2] == b'c' &&
  data[3] == b'f'
}

///|
fn has_required_truetype_tables(ttf : BytesView) -> Bool {
  @pdflite.pdf_truetype_table(ttf, "head") is Some(_) &&
  @pdflite.pdf_truetype_table(ttf, "maxp") is Some(_) &&
  @pdflite.pdf_truetype_table(ttf, "hmtx") is Some(_) &&
  @pdflite.pdf_truetype_table(ttf, "loca") is Some(_) &&
  @pdflite.pdf_truetype_table(ttf, "glyf") is Some(_) &&
  @pdflite.pdf_truetype_table(ttf, "OS/2") is Some(_)
}

///|
/// Extract a standalone TrueType (.ttf) byte buffer from either a .ttf file
/// or a specific face inside a TrueType Collection (.ttc) file.
pub fn extract_ttf_from_font_bytes(
  data : BytesView,
  face_index~ : Int32 = 0,
) -> Bytes? {
  if data.length() < 12 {
    return None
  }
  if is_sfnt_truetype_header(data, 0) {
    return if has_required_truetype_tables(data) {
      Some(data.to_owned())
    } else {
      None
    }
  }
  if !is_ttc_header(data) {
    return None
  }
  guard read_be_u32_as_int(data, 8) is Some(num_fonts) else { return None }
  if face_index < 0 || face_index >= num_fonts {
    return None
  }
  guard read_be_u32_as_int(data, 12 + face_index * 4) is Some(sfnt_offset) else {
    return None
  }
  if !is_sfnt_truetype_header(data, sfnt_offset) {
    return None
  }
  guard read_be_u16(data, sfnt_offset + 4) is Some(num_tables) else {
    return None
  }
  let dir_size = 12 + num_tables * 16
  if sfnt_offset + dir_size > data.length() {
    return None
  }
  let tables : Array[(Int32, Int32, Int32)] = Array(capacity=num_tables)
  let mut total_size = dir_size
  for i in 0..<num_tables {
    let entry_off = sfnt_offset + 12 + i * 16
    guard read_be_u32_as_int(data, entry_off + 8) is Some(t_offset) else {
      return None
    }
    guard read_be_u32_as_int(data, entry_off + 12) is Some(t_length) else {
      return None
    }
    if t_offset < 0 || t_length < 0 || t_offset + t_length > data.length() {
      return None
    }
    let padded = (t_length + 3) & -4
    tables.push((entry_off, t_offset, t_length))
    total_size += padded
  }
  let out : Array[Byte] = Array::make(total_size, b'\x00')
  for i in 0..<dir_size {
    out[i] = data[sfnt_offset + i]
  }
  let mut write_cursor = dir_size
  for i in 0..<num_tables {
    let (entry_off, t_offset, t_length) = tables[i]
    let out_entry_off = 12 + i * 16
    write_be_u32(out, out_entry_off + 8, write_cursor)
    for j in 0..<t_length {
      out[write_cursor + j] = data[t_offset + j]
    }
    ignore(entry_off)
    write_cursor += (t_length + 3) & -4
  }
  let ttf = Bytes::from_array(out)
  if has_required_truetype_tables(ttf[:]) {
    Some(ttf)
  } else {
    None
  }
}

///|
fn font_covers_codepoints(ttf : BytesView, required : ArrayView[Int32]) -> Bool {
  let missing : Map[Int32, Bool] = Map([])
  let mut remaining = 0
  for cp in required {
    if cp >= 0x80 && !missing.contains(cp) {
      missing[cp] = true
      remaining += 1
    }
  }
  if remaining == 0 {
    return true
  }
  for entry in @pdflite.pdf_truetype_cmap_glyphs(ttf) {
    if missing.contains(entry.codepoint) && entry.glyph_index > 0 {
      missing.remove(entry.codepoint)
      remaining -= 1
      if remaining == 0 {
        return true
      }
    }
  }
  false
}

///|
fn system_chinese_font_candidates() -> Array[(String, String)] {
  let candidates : Array[(String, String)] = []
  match @env.get_env_var("PDF_WATERMARK_FONT_PATH") {
    Some(custom_path) if custom_path.length() > 0 =>
      candidates.push(("CustomUnicodeFont", custom_path))
    _ => ()
  }
  candidates.push(
    ("STHeitiSC-Light", "/System/Library/Fonts/STHeiti Light.ttc"),
  )
  candidates.push(
    ("STHeitiSC-Medium", "/System/Library/Fonts/STHeiti Medium.ttc"),
  )
  candidates.push(
    ("ArialUnicodeMS", "/System/Library/Fonts/Supplemental/Arial Unicode.ttf"),
  )
  candidates.push(("ArialUnicodeMS", "/Library/Fonts/Arial Unicode.ttf"))
  candidates.push(
    ("STSongti-SC-Regular", "/System/Library/Fonts/Supplemental/Songti.ttc"),
  )
  candidates.push(
    ("NotoSansCJK-SC", "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc"),
  )
  candidates.push(
    ("NotoSansSC", "/usr/share/fonts/truetype/noto/NotoSansSC-Regular.ttf"),
  )
  candidates
}

///|
/// Locate a system TrueType font that supports the Unicode codepoints in `text`
/// and embed the required subset into `doc` as a `PdfFontPack`.
pub async fn embed_system_unicode_fontpack(
  doc : @pdflite.PdfDocument,
  text : String,
) -> (@pdflite.PdfFontPack, String) {
  let codepoints = collect_truetype_codepoints(text)
  let mut fallback : (Bytes, String)? = None
  for candidate in system_chinese_font_candidates() {
    let (font_name, path) = candidate
    if !@fs.exists(path) {
      continue
    }
    let raw_bytes = @fs.read_binary(path) catch { _ => continue }
    guard extract_ttf_from_font_bytes(raw_bytes[:]) is Some(ttf) else {
      continue
    }
    if font_covers_codepoints(ttf[:], codepoints[:]) {
      let pack = doc.embed_truetype(
        ttf[:],
        font_name,
        codepoints[:],
        @pdflite.PdfWinAnsiEncoding,
      ) catch {
        _ => continue
      }
      return (pack, font_name)
    } else if fallback is None {
      fallback = Some((ttf, font_name))
    }
  }
  match fallback {
    Some((ttf, font_name)) => {
      let pack = doc.embed_truetype(
        ttf[:],
        font_name,
        codepoints[:],
        @pdflite.PdfWinAnsiEncoding,
      )
      (pack, font_name)
    }
    None =>
      raise SystemFontError::NoSuitableUnicodeFont(
        "未找到可用的系统 TrueType 中文字体（例如 STHeiti Light.ttc 或 Arial Unicode.ttf）",
      )
  }
}
