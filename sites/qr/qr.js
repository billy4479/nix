const input = document.querySelector("#text");
const status = document.querySelector("#status");
const result = document.querySelector("#result");
const canvas = document.querySelector("#code");
const download = document.querySelector("#download");

const encoder = new TextEncoder();
qrcode.stringToBytes = (text) => encoder.encode(text);

input.addEventListener("input", () => {
  result.hidden = true;
  status.textContent = "";
});

document.querySelector("#generate").addEventListener("click", () => {
  const text = input.value;
  if (!text) {
    status.textContent = "Enter text or a URL first.";
    input.focus();
    return;
  }

  const qr = qrcode(0, "M");
  qr.addData(text);
  try {
    qr.make();
  } catch {
    status.textContent = "This text is too long for a single QR code.";
    return;
  }

  const cellSize = 8;
  const margin = 4 * cellSize;
  const size = qr.getModuleCount() * cellSize + 2 * margin;
  canvas.width = canvas.height = size;
  const context = canvas.getContext("2d");
  context.fillStyle = "white";
  context.fillRect(0, 0, size, size);
  context.translate(margin, margin);
  qr.renderTo2dContext(context, cellSize);

  download.href = canvas.toDataURL("image/png");
  result.hidden = false;
  status.textContent = "QR code ready.";
});
