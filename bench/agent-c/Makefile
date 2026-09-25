CC      = gcc
WARN    = -Wall -Wextra -Wconversion -Wshadow
CFLAGS  = -O2 -std=gnu17 -pthread $(WARN) $(shell pkg-config --cflags openssl jansson libnghttp2)
LDLIBS  = $(shell pkg-config --libs openssl jansson libnghttp2)
RELEASE = -Oz -flto -ffunction-sections -fdata-sections

build/minagent-c: main.c | build
	$(CC) $(CFLAGS) -o $@ main.c $(LDLIBS)

release: main.c | build
	$(CC) $(CFLAGS) $(RELEASE) -Wl,--gc-sections -s -o build/minagent-c main.c $(LDLIBS)

test: main.c | build
	$(CC) -DTEST $(CFLAGS) -o build/test-c main.c $(LDLIBS)
	./build/test-c

format:
	clang-format -i main.c

build:
	mkdir -p build

clean:
	rm -f build/minagent-c build/test-c

.PHONY: release test format clean
