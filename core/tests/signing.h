// Made-up signed documents for the tests. They are really signed if openssl is installed.
#pragma once
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iterator>
#include <qpdf/Buffer.hh>
#include <qpdf/QPDF.hh>
#include <qpdf/QPDFWriter.hh>
#include <string>

namespace signing {

inline std::string slurp(const std::filesystem::path &p) {
  std::ifstream f(p, std::ios::binary);
  return {std::istreambuf_iterator<char>(f), {}};
}
inline void spill(const std::filesystem::path &p, const std::string &bytes) { std::ofstream(p, std::ios::binary | std::ios::trunc) << bytes; }

inline std::string run(const std::string &command, int *code = nullptr) {
  std::string out;
  FILE *p = popen((command + " 2>&1").c_str(), "r");
  char buffer[4096];
  for (size_t n; p && (n = fread(buffer, 1, sizeof buffer, p)) > 0;) out.append(buffer, n);
  const int status = p ? pclose(p) : -1;
  if (code) *code = status;
  return out;
}
inline bool installed(const std::string &tool) { return system(("command -v " + tool + " >/dev/null 2>&1").c_str()) == 0; }

enum class Form { Table, Stream };

inline std::string write(QPDF &pdf, Form form) {
  QPDFWriter w(pdf);
  w.setOutputMemory();
  w.setObjectStreamMode(form == Form::Stream ? qpdf_o_generate : qpdf_o_disable);
  w.setDeterministicID(true);
  w.write();
  auto b = w.getBufferSharedPointer();
  return {reinterpret_cast<const char *>(b->getBuffer()), b->getSize()};
}

constexpr size_t kRoom = 4096;

// The value of a signature that `sign` fills in later.
inline QPDFObjectHandle blank(QPDF &pdf, const std::string &extra) {
  auto s = QPDFObjectHandle::parse(&pdf, "<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /ByteRange [0 1111111111 2222222222 1333333333] " + extra + " >>");
  s.replaceKey("/Contents", QPDFObjectHandle::newString(std::string(kRoom, '\0')));
  return pdf.makeIndirectObject(s);
}

// Signs the first blank signature in the file.
inline std::string sign(std::string bytes, const std::filesystem::path &folder) {
  const size_t from = bytes.find("<" + std::string(2 * kRoom, '0') + ">"), to = from + 2 * kRoom + 2;
  const std::string blankRange = "[ 0 1111111111 2222222222 1333333333 ]";
  const size_t range = bytes.find(blankRange);
  if (from == std::string::npos || range == std::string::npos) throw std::runtime_error("no blank signature in the file");
  std::string real = "[ 0 " + std::to_string(from) + " " + std::to_string(to) + " " + std::to_string(bytes.size() - to) + " ";
  real.resize(blankRange.size() - 1, ' ');
  bytes.replace(range, blankRange.size(), real + "]");
  std::string signature(kRoom, '\x5A');
  if (installed("openssl")) {
    const std::string key = (folder / "key.pem").string(), certificate = (folder / "certificate.pem").string();
    if (!std::filesystem::exists(key))
      run("openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=Quire-Test -keyout '" + key + "' -out '" + certificate + "'");
    spill(folder / "signed.bin", bytes.substr(0, from) + bytes.substr(to));
    run("openssl cms -sign -binary -md sha256 -outform DER -in '" + (folder / "signed.bin").string() + "' -signer '" + certificate + "' -inkey '" + key +
        "' -out '" + (folder / "signature.der").string() + "'");
    signature = slurp(folder / "signature.der");
    if (signature.empty() || signature.size() > kRoom) throw std::runtime_error("openssl didn't sign");
  }
  signature.resize(kRoom, '\0');
  std::string hex = "<";
  for (unsigned char c : signature) {
    char two[3];
    snprintf(two, sizeof two, "%02x", c);
    hex += two;
  }
  return bytes.replace(from, to - from, hex + ">");
}

// True if pdfsig says so, or isn't there to ask.
inline bool isValid(const std::string &bytes, const std::filesystem::path &folder) {
  if (!installed("openssl") || !installed("pdfsig")) return true;
  spill(folder / "asked.pdf", bytes);
  return run("pdfsig -nocert '" + (folder / "asked.pdf").string() + "'").find("Signature Validation: Signature is Valid") != std::string::npos;
}

// What a certification or a lock says about changes: 1, 2 or 3.
inline std::string certification(const std::string &level) {
  return "/Reference [<< /Type /SigRef /TransformMethod /DocMDP /TransformParams << /Type /TransformParams /V /1.2 " + level + " >> >>]";
}

}  // namespace signing
