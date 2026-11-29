window.addEventListener('error', e => {
  window.__LAST_ERR = { message: e.message, lineno: e.lineno, colno: e.colno, filename: e.filename, error: String(e.error) };
  console.error('App Error:', e);
});

const form = document.querySelector('#watermark-form');
const fields = form.elements;
const save = document.querySelector('#save');
const reveal = document.querySelector('#reveal');
const statusEl = document.querySelector('#status');
const stamps = document.querySelector('#stamps');
const customRangeRow = document.querySelector('#custom-range-row');
const previewDesc = document.querySelector('#preview-desc');

// PDF Dropzone elements
const pdfDropzone = document.querySelector('#pdf-dropzone');
const pdfPrompt = document.querySelector('#pdf-prompt');
const pdfPromptText = document.querySelector('#pdf-prompt-text');
const pdfSelected = document.querySelector('#pdf-selected');
const selectedPdfName = document.querySelector('#selected-pdf-name');
const reselectPdf = document.querySelector('#reselect-pdf');

// Image Dropzone elements
const textSection = document.querySelector('#text-section');
const imageSection = document.querySelector('#image-section');
const imageDropzone = document.querySelector('#image-dropzone');
const imagePrompt = document.querySelector('#image-prompt');
const imagePromptText = document.querySelector('#image-prompt-text');
const imageSelected = document.querySelector('#image-selected');
const selectedImageName = document.querySelector('#selected-image-name');
const imageThumbnail = document.querySelector('#image-thumbnail');
const imagePdfBadge = document.querySelector('#image-pdf-badge');
const reselectImage = document.querySelector('#reselect-image');

const bridge = window.__MoonBit__?.app || new Proxy({}, {
  get: (_, prop) => (...args) => {
    if (window.__MoonBit__?.app?.[prop]) {
      return window.__MoonBit__.app[prop](...args);
    }
    return Promise.reject(new Error(`Bridge not ready: ${prop}`));
  }
});

let busy = false;
let sourcePdf = null;
let sourceImage = null;
let imagePreviewUrl = null;
let suppressClickUntil = 0;
let pdfPageSize = { width: 595, height: 842 };

const sheetWrapper = document.querySelector('.sheet-wrapper');
const sheetEl = document.querySelector('.sheet');
const measureCanvas = document.createElement('canvas');
const measureCtx = measureCanvas.getContext('2d');

function announce(message, error = false) {
  statusEl.textContent = message;
  statusEl.classList.toggle('error', error);
}

function isImageMode() {
  return fields.watermarkType.value === 'image';
}

function updateWatermarkType() {
  const imageMode = isImageMode();
  textSection.hidden = imageMode;
  imageSection.hidden = !imageMode;

  document.querySelectorAll('.text-setting').forEach(el => {
    el.hidden = imageMode;
  });
  document.querySelectorAll('.image-setting').forEach(el => {
    el.hidden = !imageMode;
  });

  if (imageMode) {
    if (fields.opacity.value === '40') {
      fields.opacity.value = '85';
    }
    previewDesc.textContent = '印章 / 图片效果示意';
  } else {
    if (fields.opacity.value === '85') {
      fields.opacity.value = '40';
    }
    previewDesc.textContent = '文字水印效果示意';
  }

  updateModeVisibility();
  updatePreview();
  updateForm();
}

function updateModeVisibility() {
  const centered = fields.style.value === 'centered';
  const isCustomRange = fields.pageRangeMode.value === 'custom';
  const imageMode = isImageMode();

  document.querySelectorAll('.tiled-only').forEach(el => {
    const shouldHide = imageMode || centered;
    el.hidden = shouldHide;
    el.querySelectorAll?.('input')?.forEach(inp => (inp.disabled = shouldHide));
  });

  customRangeRow.hidden = !isCustomRange;
  fields.customRange.disabled = !isCustomRange;
}

function readFiniteNumber(input, fallback) {
  const val = input?.valueAsNumber;
  return Number.isFinite(val) ? val : fallback;
}

function measureTextStampPts(text, fontSize) {
  const lines = text.split(/\r?\n/);
  const hasNonAscii = /[^\x20-\x7e]/.test(text);
  const fontFamily = hasNonAscii
    ? '"STHeiti Light", "STHeiti", "PingFang SC", sans-serif'
    : 'Helvetica, Arial, sans-serif';
  let maxWidth = 0;
  if (measureCtx) {
    measureCtx.font = `400 ${fontSize}px ${fontFamily}`;
    for (const line of lines) {
      const w = measureCtx.measureText(line).width;
      if (w > maxWidth) maxWidth = w;
    }
  } else {
    for (const line of lines) {
      const w = line.length * fontSize * (hasNonAscii ? 1.0 : 0.6);
      if (w > maxWidth) maxWidth = w;
    }
  }
  const height = fontSize + Math.max(0, lines.length - 1) * (fontSize * 1.25);
  return { width: Math.max(1, maxWidth), height: Math.max(1, height) };
}

function computeLayoutJS({ style, pageWidth, pageHeight, stampWidth, stampHeight, rotate, marginRight, marginBottom }) {
  const angle = (rotate * Math.PI) / 180;
  const sin = Math.abs(Math.sin(angle));
  const cos = Math.abs(Math.cos(angle));
  const boxW = stampWidth * cos + stampHeight * sin;
  const boxH = stampWidth * sin + stampHeight * cos;
  const scaleX = boxW > 0 ? (pageWidth * 0.97) / boxW : 1;
  const scaleY = boxH > 0 ? (pageHeight * 0.97) / boxH : 1;
  const scale = Math.min(1, scaleX, scaleY);

  if (style === 'centered') {
    return {
      scale,
      stamps: [{ x: pageWidth / 2, y: pageHeight / 2 }],
    };
  }

  const markW = boxW * scale;
  const markH = boxH * scale;
  const stepX = markW + marginRight;
  const stepY = markH + marginBottom;
  const cols = stepX > 0 ? Math.floor((pageWidth - markW) / stepX) + 1 : 1;
  const rows = stepY > 0 ? Math.floor((pageHeight - markH) / stepY) + 1 : 1;
  const safeCols = Math.max(1, Math.min(cols, 100));
  const safeRows = Math.max(1, Math.min(rows, 100));
  const firstX = (pageWidth - (safeCols - 1) * stepX) / 2;
  const firstY = (pageHeight + (safeRows - 1) * stepY) / 2;

  const list = [];
  for (let r = 0; r < safeRows; r++) {
    for (let c = 0; c < safeCols; c++) {
      list.push({
        x: firstX + c * stepX,
        y: firstY - r * stepY,
      });
    }
  }
  return { scale, stamps: list };
}

function updateSheetAspectRatio() {
  if (!sheetEl || !sheetWrapper) return;
  const w = pdfPageSize.width || 595;
  const h = pdfPageSize.height || 842;
  sheetEl.style.aspectRatio = `${w} / ${h}`;
  sheetWrapper.style.maxWidth = w >= h ? '290px' : '220px';
}

function updatePreview() {
  const imageMode = isImageMode();
  const opacity = Math.max(0, Math.min(1, readFiniteNumber(fields.opacity, 40) / 100));
  updateSheetAspectRatio();

  if (!imageMode) {
    const centered = fields.style.value === 'centered';
    const rotate = centered ? 0 : readFiniteNumber(fields.rotate, -45);
    const marginRight = Math.max(0, readFiniteNumber(fields.marginRight, 150));
    const marginBottom = Math.max(0, readFiniteNumber(fields.marginBottom, 150));
    const text = fields.text.value.trim() || 'CONFIDENTIAL';
    const color = fields.color.value || '#cc3333';
    const fontSize = Math.max(1, readFiniteNumber(fields.textSize, 48));

    stamps.dataset.mode = 'text';
    stamps.toggleAttribute('data-centered', centered);
    delete stamps.dataset.pos;

    const { width: stampW, height: stampH } = measureTextStampPts(text, fontSize);
    const layout = computeLayoutJS({
      style: centered ? 'centered' : 'tiled',
      pageWidth: pdfPageSize.width,
      pageHeight: pdfPageSize.height,
      stampWidth: stampW,
      stampHeight: stampH,
      rotate,
      marginRight,
      marginBottom,
    });

    const sheetWidthPx = sheetEl?.clientWidth || (pdfPageSize.width >= pdfPageSize.height ? 290 : 220);
    const pxScale = sheetWidthPx / pdfPageSize.width;
    const effFontPx = Math.max(4, fontSize * layout.scale * pxScale);

    stamps.replaceChildren(
      ...layout.stamps.map(coord => {
        const div = document.createElement('div');
        div.className = 'stamp-text-item';
        div.textContent = text;
        div.style.color = color;
        div.style.opacity = opacity;
        div.style.fontSize = `${effFontPx}px`;
        div.style.left = `${(coord.x / pdfPageSize.width) * 100}%`;
        div.style.top = `${((pdfPageSize.height - coord.y) / pdfPageSize.height) * 100}%`;
        div.style.transform = `translate(-50%, -50%) rotate(${-rotate}deg)`;
        return div;
      }),
    );
  } else {
    const position = fields.imagePosition.value;
    const scalePercent = Math.max(5, Math.min(100, fields.imageScale.valueAsNumber || 35));
    const scaleToFit = fields.scaleToFit.checked;

    stamps.dataset.mode = 'image';
    stamps.dataset.pos = position;
    stamps.removeAttribute('data-centered');

    if (imagePreviewUrl) {
      const img = document.createElement('img');
      img.className = 'stamp-preview-img';
      img.src = imagePreviewUrl;
      img.style.opacity = opacity;
      if (scaleToFit) {
        img.style.width = '100%';
        img.style.height = '100%';
        img.style.objectFit = 'contain';
      } else {
        img.style.width = `${scalePercent}%`;
        img.style.height = 'auto';
      }
      if (position === 'diagonal') {
        img.style.transform = 'rotate(-30deg)';
      }
      stamps.replaceChildren(img);
    } else {
      const ph = document.createElement('div');
      ph.className = 'stamp-placeholder';
      ph.textContent = '印章预览';
      ph.style.opacity = opacity;
      stamps.replaceChildren(ph);
    }
  }
}

function updateForm() {
  const imageMode = isImageMode();
  const hasContent = imageMode ? Boolean(sourceImage) : Boolean(fields.text.value.trim());

  save.disabled = busy || !sourcePdf || !hasContent || !form.checkValidity();
  reveal.disabled = busy;
}

function setPdfSource(filePath, pageWidth = null, pageHeight = null) {
  if (!filePath) return;
  sourcePdf = filePath;
  if (typeof pageWidth === 'number' && pageWidth > 0 && typeof pageHeight === 'number' && pageHeight > 0) {
    pdfPageSize = { width: pageWidth, height: pageHeight };
  }
  const fileName = filePath.split(/[/\\]/).pop();
  selectedPdfName.textContent = fileName;
  selectedPdfName.title = filePath;
  pdfPrompt.hidden = true;
  pdfSelected.hidden = false;
  reveal.hidden = true;
  announce('');
  updatePreview();
  updateForm();
}

function setImageSource(filePath, previewUrl = null) {
  if (!filePath) return;
  sourceImage = filePath;
  const fileName = filePath.split(/[/\\]/).pop();
  selectedImageName.textContent = fileName;
  selectedImageName.title = filePath;
  const isPdf = fileName.toLowerCase().endsWith('.pdf');
  if (isPdf) {
    imageThumbnail.hidden = true;
    imageThumbnail.removeAttribute('src');
    if (imagePdfBadge) imagePdfBadge.hidden = false;
  } else if (previewUrl) {
    imagePreviewUrl = previewUrl;
    imageThumbnail.src = previewUrl;
    imageThumbnail.hidden = false;
    if (imagePdfBadge) imagePdfBadge.hidden = true;
  } else {
    imagePreviewUrl = null;
    imageThumbnail.hidden = true;
    imageThumbnail.removeAttribute('src');
    if (imagePdfBadge) imagePdfBadge.hidden = true;
  }
  imagePrompt.hidden = true;
  imageSelected.hidden = false;
  announce('');
  updatePreview();
  updateForm();
}

async function handleChoosePdf() {
  if (Date.now() < suppressClickUntil) return;
  if (busy || !bridge?.choosePdf) return;
  busy = true;
  updateForm();
  try {
    const res = await bridge.choosePdf();
    if (res?.path) {
      setPdfSource(res.path, res.page_width, res.page_height);
    }
  } catch {
    announce('打开 PDF 文件失败，请重试。', true);
  } finally {
    busy = false;
    updateForm();
  }
}

async function handleChooseImage() {
  if (Date.now() < suppressClickUntil) return;
  if (busy || !bridge?.chooseImage) return;
  busy = true;
  updateForm();
  try {
    const res = await bridge.chooseImage();
    if (res?.path) {
      setImageSource(res.path, res.preview_data_url);
    }
  } catch {
    announce('文件格式不支持，仅支持 PNG、JPG、JPEG 或 PDF 印章文件。', true);
  } finally {
    busy = false;
    updateForm();
  }
}

function getPageRangeOption() {
  const mode = fields.pageRangeMode.value;
  if (mode === 'all') return 'all';
  if (mode === 'skip-first') return 'skip-first';
  return fields.customRange.value.trim() || 'all';
}

async function tryReveal() {
  try {
    await bridge?.revealPdf();
  } catch {
    announce('PDF 已保存，但无法在文件管理器中显示。', true);
  }
}

// 点击与键盘触发
pdfDropzone.addEventListener('click', e => {
  if (Date.now() < suppressClickUntil) {
    e.preventDefault();
    e.stopPropagation();
    return;
  }
  if (sourcePdf) return; // 已选择文件时，点击整栏不弹出文件框，需点击“更改”
  handleChoosePdf();
});
reselectPdf.addEventListener('click', e => {
  e.stopPropagation();
  handleChoosePdf();
});
pdfDropzone.addEventListener('keydown', e => {
  if (e.key === 'Enter' || e.key === ' ') {
    e.preventDefault();
    handleChoosePdf();
  }
});

imageDropzone.addEventListener('click', e => {
  if (Date.now() < suppressClickUntil) {
    e.preventDefault();
    e.stopPropagation();
    return;
  }
  if (sourceImage) return; // 已选择图片时，点击整栏不弹出文件框，需点击“更改”
  handleChooseImage();
});
reselectImage.addEventListener('click', e => {
  e.stopPropagation();
  handleChooseImage();
});
imageDropzone.addEventListener('keydown', e => {
  if (e.key === 'Enter' || e.key === ' ') {
    e.preventDefault();
    handleChooseImage();
  }
});

function readFileAsBase64(file) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => {
      const result = reader.result;
      const base64 = typeof result === 'string' ? result.split(',')[1] : '';
      resolve(base64);
    };
    reader.onerror = reject;
    reader.readAsDataURL(file);
  });
}

async function handleDroppedPdf(file) {
  if (!file || !file.name.toLowerCase().endsWith('.pdf')) {
    announce('文件格式不支持，仅支持 .pdf 文件。', true);
    return;
  }
  announce('正在载入拖入的 PDF 文件……');
  try {
    if (file.path && bridge?.openPdfPath) {
      const res = await bridge.openPdfPath({ path: file.path });
      if (res?.path) {
        setPdfSource(res.path, res.page_width, res.page_height);
        announce(`已载入：${file.name}`);
        return;
      }
    }
    const base64Data = await readFileAsBase64(file);
    if (bridge?.dropPdfData) {
      const res = await bridge.dropPdfData({ name: file.name, data: base64Data });
      if (res?.path) {
        setPdfSource(res.path, res.page_width, res.page_height);
        selectedPdfName.textContent = file.name;
        announce(`已载入：${file.name}`);
      }
    }
  } catch (err) {
    announce(`无法载入拖入的 PDF: ${err?.message || '读取错误'}`, true);
  }
}

async function handleDroppedImage(file) {
  if (!file || !file.name.match(/\.(png|jpe?g|pdf)$/i)) {
    announce('文件格式不支持，仅支持 PNG、JPG、JPEG 或 PDF 印章文件。', true);
    return;
  }
  announce('正在载入水印图片……');
  try {
    if (file.path && bridge?.openImagePath) {
      const res = await bridge.openImagePath({ path: file.path });
      if (res?.path) {
        setImageSource(res.path, res.preview_data_url);
        announce(`已载入印章：${file.name}`);
        return;
      }
    }
    const base64Data = await readFileAsBase64(file);
    if (bridge?.dropImageData) {
      const res = await bridge.dropImageData({ name: file.name, data: base64Data });
      if (res?.path) {
        setImageSource(res.path, res.preview_data_url);
        selectedImageName.textContent = file.name;
        announce(`已载入印章：${file.name}`);
      }
    }
  } catch (err) {
    announce(`无法载入拖入的图片: ${err?.message || '读取错误'}`, true);
  }
}

// PDF 拖拽事件
pdfDropzone.addEventListener('dragover', e => {
  e.preventDefault();
  e.stopPropagation();
  pdfDropzone.classList.add('dragover');
  pdfPromptText.textContent = '松开鼠标添加此 PDF 文件';
});
pdfDropzone.addEventListener('dragleave', e => {
  e.preventDefault();
  e.stopPropagation();
  pdfDropzone.classList.remove('dragover');
  pdfPromptText.textContent = '点击选择 或 拖拽 PDF 文件至此';
});
pdfDropzone.addEventListener('drop', async e => {
  e.preventDefault();
  e.stopPropagation();
  suppressClickUntil = Date.now() + 1000;
  pdfDropzone.classList.remove('dragover');
  pdfPromptText.textContent = '点击选择 或 拖拽 PDF 文件至此';

  const file = e.dataTransfer?.files?.[0];
  if (!file) return;

  if (file.name.toLowerCase().endsWith('.pdf')) {
    await handleDroppedPdf(file);
  } else {
    announce('请拖入有效的 .pdf 文件。', true);
  }
});

// Image 拖拽事件
imageDropzone.addEventListener('dragover', e => {
  e.preventDefault();
  e.stopPropagation();
  imageDropzone.classList.add('dragover');
  imagePromptText.textContent = '松开鼠标添加此印章/图片';
});
imageDropzone.addEventListener('dragleave', e => {
  e.preventDefault();
  e.stopPropagation();
  imageDropzone.classList.remove('dragover');
  imagePromptText.textContent = '点击选择 或 拖拽图片至此 (PNG / JPG / PDF)';
});
imageDropzone.addEventListener('drop', async e => {
  e.preventDefault();
  e.stopPropagation();
  suppressClickUntil = Date.now() + 1000;
  imageDropzone.classList.remove('dragover');
  imagePromptText.textContent = '点击选择 或 拖拽图片至此 (PNG / JPG / PDF)';

  const file = e.dataTransfer?.files?.[0];
  if (!file) return;

  if (file.name.match(/\.(png|jpe?g|pdf)$/i)) {
    await handleDroppedImage(file);
  } else {
    announce('请拖入有效的图片或印章文件 (PNG / JPG / PDF)。', true);
  }
});

// 全窗口拖拽兜底
window.addEventListener('dragover', e => {
  e.preventDefault();
  document.body.classList.add('dragover');
});
window.addEventListener('dragleave', e => {
  if (e.relatedTarget === null) {
    document.body.classList.remove('dragover');
  }
});
window.addEventListener('drop', async e => {
  e.preventDefault();
  suppressClickUntil = Date.now() + 1000;
  document.body.classList.remove('dragover');
  const file = e.dataTransfer?.files?.[0];
  if (!file) return;

  const isPdf = file.name.toLowerCase().endsWith('.pdf');
  const isImage = file.name.match(/\.(png|jpe?g|pdf)$/i);

  if (isPdf) {
    await handleDroppedPdf(file);
  } else if (isImage && isImageMode()) {
    await handleDroppedImage(file);
  }
});

// 表单输入与联动监听
function handleFormChange(event) {
  const name = event?.target?.name;
  if (name === 'imageScaleRange') {
    fields.imageScale.value = fields.imageScaleRange.value;
  } else if (name === 'imageScale') {
    fields.imageScaleRange.value = fields.imageScale.value;
  } else if (name === 'scaleToFit') {
    fields.imageScale.disabled = fields.scaleToFit.checked;
    fields.imageScaleRange.disabled = fields.scaleToFit.checked;
  } else if (name === 'watermarkType') {
    updateWatermarkType();
  } else if (name === 'style' || name === 'pageRangeMode' || name === 'imagePosition') {
    updateModeVisibility();
  }
  updatePreview();
  updateForm();
}

form.addEventListener('input', handleFormChange);
form.addEventListener('change', handleFormChange);

reveal.addEventListener('click', tryReveal);

// 保存执行水印
form.addEventListener('submit', async event => {
  event.preventDefault();
  if (busy || !bridge?.applyWatermarkNative || !sourcePdf) return;

  busy = true;
  updateForm();
  announce('正在处理并保存水印 PDF……');

  const imageMode = isImageMode();
  const pageRange = getPageRangeOption();
  const opacity = Math.max(0, Math.min(1, readFiniteNumber(fields.opacity, 40) / 100));

  const payload = imageMode
    ? {
        watermark_type: 'image',
        image_path: sourceImage,
        style: fields.imagePosition.value,
        opacity: opacity,
        scale: readFiniteNumber(fields.imageScale, 35) / 100,
        scale_to_fit: fields.scaleToFit.checked,
        page_range: pageRange,
      }
    : {
        watermark_type: 'text',
        text: fields.text.value.trim(),
        font_size: readFiniteNumber(fields.textSize, 48),
        style: fields.style.value,
        opacity: opacity,
        rotate: fields.style.value === 'centered' ? 0 : readFiniteNumber(fields.rotate, -45),
        margin_right: Math.max(0, readFiniteNumber(fields.marginRight, 150)),
        margin_bottom: Math.max(0, readFiniteNumber(fields.marginBottom, 150)),
        color_hex: fields.color.value || '#cc3333',
        page_range: pageRange,
      };

  try {
    const res = await bridge.applyWatermarkNative(payload);
    if (res?.path) {
      announce(`保存成功！已输出至：${res.path}`);
      reveal.hidden = false;
    } else {
      announce('已取消保存。');
    }
  } catch (err) {
    announce(`处理失败: ${err?.message || '未知错误'}`, true);
  } finally {
    busy = false;
    updateForm();
  }
});

// 快捷键支持
window.addEventListener('keydown', event => {
  const isCmdOrCtrl = event.metaKey || event.ctrlKey;
  if (!isCmdOrCtrl) return;
  if (event.key.toLowerCase() === 'o') {
    event.preventDefault();
    handleChoosePdf();
  } else if (event.key.toLowerCase() === 's') {
    event.preventDefault();
    if (!save.disabled) form.requestSubmit();
  }
});

if (!window.__MoonBit__?.app && !window.__MoonBitBridge) announce('请在桌面应用中运行。', true);

// 挂载到 window 方便调试与验证
window.__app = {
  updateWatermarkType,
  updatePreview,
  updateForm,
  handleDroppedPdf,
  handleDroppedImage,
  setPdfSource,
  setImageSource
};

// 初始化
try {
  updateWatermarkType();
} catch (e) {
  console.error('Init error:', e);
}
