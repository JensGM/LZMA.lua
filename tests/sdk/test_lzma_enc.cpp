// The fixtures of Lzma.encode (tests/fixtures/lzma-enc, MANIFEST.txt): the LZMA SDK's encoder
// (LzmaEncode, btMode 1, numHashBytes 4, one thread) with the properties of each line must give
// the committed stream to the byte. tests/run.lua checks that the Lua encoder gives the same
// streams, so the two encoders agree. The input of a line is the bytes of a stream of
// tests/fixtures/lzma (decoded here with the SDK's decoder). `make test-sdk` builds and runs it.
//
//     test_lzma_enc ROOT            checks every line
//     test_lzma_enc ROOT --write    writes the streams again (after a change of MANIFEST.txt)
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

#include "LzmaDec.h"
#include "LzmaEnc.h"

namespace {
void* alloc_fn(ISzAllocPtr, size_t size) { return std::malloc(size); }
void free_fn(ISzAllocPtr, void* address) { std::free(address); }
const ISzAlloc ALLOC = {alloc_fn, free_fn};

std::string read_file(const std::string& path, bool& ok) {
    std::ifstream f(path, std::ios::binary);
    ok = static_cast<bool>(f);
    std::ostringstream s;
    s << f.rdbuf();
    return s.str();
}

struct Source {
    int lc, lp, pb;
    std::size_t size;
};
}  // namespace

int main(int argc, char** argv) {
    if (argc < 2) {
        std::fprintf(stderr, "usage: test_lzma_enc ROOT [--write]\n");
        return 2;
    }
    const std::string root = argv[1];
    const bool write = argc > 2 && std::strcmp(argv[2], "--write") == 0;
    bool ok = true;
    std::map<std::string, Source> sources;
    {
        std::istringstream m(read_file(root + "/tests/fixtures/lzma/MANIFEST.txt", ok));
        std::string line;
        while (std::getline(m, line)) {
            std::istringstream l(line);
            std::string name;
            Source s{};
            unsigned long adler = 0;
            if (l >> name >> s.lc >> s.lp >> s.pb >> s.size >> adler) sources[name] = s;
        }
    }
    if (!ok || sources.empty()) {
        std::fprintf(stderr, "no tests/fixtures/lzma/MANIFEST.txt\n");
        return 1;
    }
    std::istringstream manifest(read_file(root + "/tests/fixtures/lzma-enc/MANIFEST.txt", ok));
    if (!ok) {
        std::fprintf(stderr, "no tests/fixtures/lzma-enc/MANIFEST.txt\n");
        return 1;
    }
    int lines = 0, failures = 0;
    std::string line;
    while (std::getline(manifest, line)) {
        if (line.empty() || line[0] == '#') continue;
        std::istringstream l(line);
        std::string name, source;
        int lc, lp, pb, fb, algo, end_mark;
        unsigned long dict, mc;
        if (!(l >> name >> source >> lc >> lp >> pb >> dict >> fb >> mc >> algo >> end_mark) || !sources.count(source)) {
            std::fprintf(stderr, "a bad line: %s\n", line.c_str());
            return 1;
        }
        ++lines;
        // the input: the bytes of the source stream
        const Source s = sources[source];
        bool found = false;
        const std::string packed = read_file(root + "/tests/fixtures/lzma/" + source + ".lz", found);
        std::vector<unsigned char> input(s.size + 1);
        {
            const unsigned d = 1U << 24;
            const unsigned char props[5] = {static_cast<unsigned char>((s.pb * 5 + s.lp) * 9 + s.lc), d & 255U, (d >> 8) & 255U,
                                            (d >> 16) & 255U, (d >> 24) & 255U};
            SizeT out_len = s.size, in_len = packed.size();
            ELzmaStatus status;
            const int rc = LzmaDecode(input.data(), &out_len, reinterpret_cast<const Byte*>(packed.data()), &in_len, props, 5,
                                      LZMA_FINISH_ANY, &status, &ALLOC);
            if (!found || rc != SZ_OK || out_len != s.size) {
                std::fprintf(stderr, "%s: the source %s does not decode\n", name.c_str(), source.c_str());
                ++failures;
                continue;
            }
        }
        CLzmaEncProps p;
        LzmaEncProps_Init(&p);
        p.level = 9;
        p.lc = lc;
        p.lp = lp;
        p.pb = pb;
        p.dictSize = dict ? static_cast<UInt32>(dict) : static_cast<UInt32>(s.size < 4096 ? 4096 : s.size);
        p.fb = fb;
        p.mc = static_cast<UInt32>(mc);
        p.algo = algo;
        p.btMode = 1;
        p.numHashBytes = 4;
        p.numThreads = 1;
        p.writeEndMark = end_mark;
        SizeT out_size = s.size + s.size / 2 + 1024;
        std::vector<unsigned char> out(out_size);
        unsigned char props[LZMA_PROPS_SIZE];
        SizeT props_size = LZMA_PROPS_SIZE;
        const int rc = LzmaEncode(out.data(), &out_size, input.data(), s.size, &p, props, &props_size, end_mark, nullptr,
                                  &ALLOC, &ALLOC);
        if (rc != SZ_OK) {
            std::fprintf(stderr, "%s: the encoder failed (%d)\n", name.c_str(), rc);
            ++failures;
            continue;
        }
        const std::string got(reinterpret_cast<const char*>(out.data()), out_size);
        const std::string path = root + "/tests/fixtures/lzma-enc/" + name + ".lzma";
        if (write) {
            std::ofstream(path, std::ios::binary) << got;
            continue;
        }
        bool have = false;
        const std::string want = read_file(path, have);
        if (!have || want != got) {
            std::fprintf(stderr, "%s: not the committed stream (%zu bytes, committed %zu)\n", name.c_str(), got.size(),
                         want.size());
            ++failures;
        }
    }
    std::printf("lzma-enc: %d lines, %d failures%s\n", lines, failures, write ? " (written)" : "");
    return failures ? 1 : 0;
}
