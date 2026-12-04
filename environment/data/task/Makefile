CC      ?= cc
WARN    := -std=c11 -Wall -Wextra -Werror -pthread -Iinclude
SRC     := src/kv.c

.PHONY: all test asan tsan clean

all: build/libkv.a

build/libkv.a: $(SRC) include/kv_api.h
	@mkdir -p build
	$(CC) $(WARN) -O2 -c src/kv.c -o build/kv.o
	ar rcs $@ build/kv.o

test: $(SRC) tests/test_kv.c include/kv_api.h
	@mkdir -p build
	$(CC) $(WARN) -O2 $(SRC) tests/test_kv.c -o build/test_kv
	./build/test_kv

asan: $(SRC) tests/test_kv.c include/kv_api.h
	@mkdir -p build
	$(CC) $(WARN) -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer $(SRC) tests/test_kv.c -o build/test_kv_asan
	./build/test_kv_asan

tsan: $(SRC) tests/test_kv.c include/kv_api.h
	@mkdir -p build
	$(CC) $(WARN) -O1 -g -fsanitize=thread $(SRC) tests/test_kv.c -o build/test_kv_tsan
	./build/test_kv_tsan

clean:
	rm -rf build