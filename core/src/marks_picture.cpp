// Pictures for stamps: JPEG data that goes into the file as it is, or plain rows of colours.
#include <algorithm>
#include <cmath>
#include <csetjmp>
#include <cstdio>
#include <cstring>

#include <jpeglib.h>

#include "marks.h"

namespace qc {

namespace {

constexpr int kLongest = 32767;
constexpr int64_t kMostPixels = 100000000;

[[noreturn]] void unusable() { throw MarksFailure{QC_ERR_ARGUMENT, "This picture can't be used."}; }

bool looksLikeJpeg(const Mark &m) { return m.imageSize > 4 && m.image[0] == 0xFF && m.image[1] == 0xD8 && m.image[2] == 0xFF; }

struct Trouble {
  jpeg_error_mgr base;
  jmp_buf back;
};

// Plain data only between the jumps: libjpeg is C and can't pass on an exception. `px` has to have room for `size` bytes.
// With no room, only the header is read.
bool decode(const uint8_t *data, size_t length, int most, int &w, int &h, int &parts, uint8_t *px, size_t size) {
  jpeg_decompress_struct jpeg;
  Trouble trouble;
  jpeg.err = jpeg_std_error(&trouble.base);
  trouble.base.error_exit = [](j_common_ptr c) { longjmp(reinterpret_cast<Trouble *>(c->err)->back, 1); };
  trouble.base.output_message = [](j_common_ptr) {};
  if (setjmp(trouble.back)) {
    jpeg_destroy_decompress(&jpeg);
    return false;
  }
  jpeg_create_decompress(&jpeg);
  jpeg_mem_src(&jpeg, data, (unsigned long)(length));
  jpeg_read_header(&jpeg, TRUE);
  parts = jpeg.num_components;
  bool ok = (parts == 1 || parts == 3) && jpeg.data_precision == 8 && !jpeg.arith_code && jpeg.image_width <= kLongest && jpeg.image_height <= kLongest &&
            int64_t(jpeg.image_width) * jpeg.image_height <= kMostPixels;
  if (ok && !px) {
    w = int(jpeg.image_width), h = int(jpeg.image_height);
  } else if (ok) {
    jpeg.scale_num = 1;
    for (jpeg.scale_denom = 1; jpeg.scale_denom < 8 && int64_t(w / (jpeg.scale_denom * 2)) * (h / (jpeg.scale_denom * 2)) >= most;) jpeg.scale_denom *= 2;
    jpeg.out_color_space = JCS_RGB;
    jpeg.dct_method = JDCT_ISLOW;
    jpeg_start_decompress(&jpeg);
    w = int(jpeg.output_width), h = int(jpeg.output_height);
    ok = size_t(w) * size_t(h) * 3 <= size;
    while (ok && jpeg.output_scanline < jpeg.output_height) {
      JSAMPROW row = px + size_t(jpeg.output_scanline) * size_t(w) * 3;
      jpeg_read_scanlines(&jpeg, &row, 1);
    }
    if (ok) jpeg_finish_decompress(&jpeg);
  }
  ok = ok && trouble.base.num_warnings == 0;
  jpeg_destroy_decompress(&jpeg);
  return ok;
}

}  // namespace

// Without where and with what it was taken, thumbnails and whatever follows its end. None of that is ever shown.
std::string bareJpeg(const Mark &m) {
  const uint8_t *d = m.image;
  const size_t size = m.imageSize;
  std::string out("\xFF\xD8", 2);
  auto keep = [&](size_t from, size_t to) { out.append(reinterpret_cast<const char *>(d + from), to - from); };
  size_t at = 2;
  while (at + 4 <= size) {
    if (d[at] != 0xFF) unusable();
    while (at + 1 < size && d[at + 1] == 0xFF) at++;
    if (at + 1 >= size) break;
    const int kind = d[at + 1];
    if (kind == 0xD9) return out + "\xFF\xD9";
    if (at + 4 > size) break;
    const size_t end = at + 2 + (size_t(d[at + 2]) << 8 | d[at + 3]);
    if (end > size || end < at + 4) break;
    const bool isNote = kind == 0xFE || (kind >= 0xE1 && kind <= 0xEF && kind != 0xE2 && kind != 0xEE);
    if (!isNote) keep(at, end);
    at = end;
    if (kind != 0xDA) continue;
    // Picture data, up to the next marker that isn't part of it.
    while (at + 1 < size && !(d[at] == 0xFF && d[at + 1] != 0 && (d[at + 1] < 0xD0 || d[at + 1] > 0xD7) && d[at + 1] != 0xFF)) at++;
    keep(end, std::min(at, size));
    if (at + 2 <= size && d[at + 1] == 0xD9) return out + "\xFF\xD9";
  }
  unusable();
}

Picture examinePicture(const Mark &m) {
  Picture p;
  int parts = 0;
  if (m.imageWidth < 0 || m.imageHeight < 0) unusable();
  if (looksLikeJpeg(m) && decode(m.image, m.imageSize, 0, p.width, p.height, parts, nullptr, 0)) {
    if ((m.imageWidth && m.imageWidth != p.width) || (m.imageHeight && m.imageHeight != p.height)) throw MarksFailure{QC_ERR_ARGUMENT, "This picture has another size than expected."};
    p.isJpeg = true;
    p.isGray = parts == 1;
    return p;
  }
  p.width = m.imageWidth;
  p.height = m.imageHeight;
  if (p.width <= 0 || p.height <= 0 || p.width > kLongest || p.height > kLongest || int64_t(p.width) * p.height > kMostPixels) unusable();
  if (m.imageSize != size_t(p.width) * size_t(p.height) * 4) {
    if (looksLikeJpeg(m)) unusable();
    throw MarksFailure{QC_ERR_ARGUMENT, "This picture has another size than expected."};
  }
  return p;
}

Image readPicture(const Mark &m, int most) {
  const Picture p = examinePicture(m);
  Image out;
  if (p.isJpeg) {
    // Reduced by at most 8 in each direction, but never below `most` pixels.
    std::vector<uint8_t> rgb(size_t(p.width) * size_t(p.height) * 3);
    int w = p.width, h = p.height, parts = 0;
    if (!decode(m.image, m.imageSize, std::max(most, 1), w, h, parts, rgb.data(), rgb.size())) unusable();
    out.w = w, out.h = h;
    out.px.resize(size_t(w) * size_t(h) * 4, 255);
    for (size_t i = 0; i < size_t(w) * size_t(h); i++) memcpy(&out.px[i * 4], &rgb[i * 3], 3);
    return out;
  }
  const int step = std::max(1, int(std::sqrt(double(p.width) * p.height / std::max(most, 1))));
  out.w = (p.width + step - 1) / step, out.h = (p.height + step - 1) / step;
  out.px.resize(size_t(out.w) * size_t(out.h) * 4);
  for (int y = 0; y < out.h; y++)
    for (int x = 0; x < out.w; x++) {
      unsigned long long sum[4] = {};
      int n = 0;
      for (int v = y * step; v < std::min(p.height, (y + 1) * step); v++)
        for (int u = x * step; u < std::min(p.width, (x + 1) * step); u++, n++) {
          const uint8_t *s = m.image + (size_t(v) * size_t(p.width) + size_t(u)) * 4;
          for (int c = 0; c < 3; c++) sum[c] += unsigned(s[c]) * s[3];
          sum[3] += s[3];
        }
      uint8_t *to = &out.px[(size_t(y) * size_t(out.w) + size_t(x)) * 4];
      for (int c = 0; c < 3; c++) to[c] = sum[3] ? uint8_t((sum[c] + sum[3] / 2) / sum[3]) : 0;
      to[3] = uint8_t((sum[3] + unsigned(n) / 2) / unsigned(n));
    }
  return out;
}

}  // namespace qc
