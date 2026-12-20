# LZMA SDK 24.09

The files of `C/` of the LZMA SDK 24.09 (Igor Pavlov) that the test of the fixtures needs
(`tests/sdk/test_lzma_enc.cpp`): LzmaEnc, LzFind, LzFindOpt, CpuArch and their headers, and
LzmaDec. Not changed. Built single-threaded (`Z7_ST`). The game never loads them: they only make
and check the fixtures that the Lua encoder must equal.

- Source: https://downloads.sourceforge.net/project/sevenzip/LZMA%20SDK/lzma2409.7z
  (sha256 79b39f10b7b69eea293caa90c3e7ea07faf8f01f8ae9db1bb1b90c092375e5f3)
- Licence: public domain (the SDK's lzma.txt: "LZMA SDK is placed in the public domain").
