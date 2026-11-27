"""Creates small test documents, so no sample files need to be shipped.
text_pdf() needs only the standard library; scan_png() needs Pillow."""


def text_pdf(path, lines=("Quarterly Report", "Revenue grew 12 percent in 2026.")):
    stream = b"BT /F1 20 Tf 72 700 Td " + b" 0 -40 Td ".join(b"(%s) Tj" % s.encode() for s in lines) + b" ET"
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R "
        b"/Resources << /Font << /F1 5 0 R >> >> >>",
        b"<< /Length %d >>\nstream\n" % len(stream) + stream + b"\nendstream",
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    ]
    out, offsets = b"%PDF-1.4\n", []
    for number, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % number + body + b"\nendobj\n"
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objects) + 1)
    out += b"".join(b"%010d 00000 n \n" % o for o in offsets)
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objects) + 1, xref)
    with open(path, "wb") as f:
        f.write(out)


def scan_png(path, lines=("Invoice 2026-114", "Total amount due: 4,250 rupees")):
    from PIL import Image, ImageDraw, ImageFont
    image = Image.new("RGB", (1200, 400), "white")
    draw = ImageDraw.Draw(image)
    try:
        font = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", 48)
    except OSError:
        font = ImageFont.load_default()
    for n, line in enumerate(lines):
        draw.text((60, 90 + 100 * n), line, fill="black", font=font)
    image.save(path)
