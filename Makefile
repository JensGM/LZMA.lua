# The tests of LZMA.lua.
#
#   make test        the Lua tests (tests/run.lua) with $(LUA): Lua 5.1, the game's Lua, or LuaJIT
#   make test-sdk    builds tests/sdk/test_lzma_enc.cpp with the LZMA SDK (third_party/lzma-sdk)
#                    and checks that the SDK's encoder gives the committed fixtures
#   make fixtures    writes tests/fixtures/lzma-enc/*.lzma again with the SDK (after a change of
#                    its MANIFEST.txt); then run make test
#   make clean       removes build/

LUA ?= lua5.1
CC ?= cc
CXX ?= c++
SDK := third_party/lzma-sdk
SDK_SRC := $(SDK)/LzmaEnc.c $(SDK)/LzFind.c $(SDK)/LzFindOpt.c $(SDK)/CpuArch.c $(SDK)/LzmaDec.c

.PHONY: all test test-sdk fixtures clean

all: test

test:
	$(LUA) tests/run.lua

SDK_OBJ := $(patsubst $(SDK)/%.c,build/%.o,$(SDK_SRC))

build/%.o: $(SDK)/%.c
	mkdir -p build
	$(CC) -O2 -DZ7_ST -I$(SDK) -c $< -o $@

build/test_lzma_enc: tests/sdk/test_lzma_enc.cpp $(SDK_OBJ)
	$(CXX) -O2 -std=c++17 -Wall -Wextra -DZ7_ST -I$(SDK) tests/sdk/test_lzma_enc.cpp $(SDK_OBJ) -o $@

test-sdk: build/test_lzma_enc
	build/test_lzma_enc .

fixtures: build/test_lzma_enc
	build/test_lzma_enc . --write

clean:
	rm -rf build
