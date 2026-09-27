CC      = gcc
AR      = ar
WARN    = -Wall -Wextra -Wconversion -Wshadow
CFLAGS  = -O2 -std=gnu17 -pthread $(WARN) $(shell pkg-config --cflags openssl jansson libnghttp2)
LDLIBS  = $(shell pkg-config --libs openssl jansson libnghttp2)
RELEASE = -Oz -flto -ffunction-sections -fdata-sections
HEADERS = agent.h session.h resources.h interactive.h automation.h packages.h extensions.h themes.h

all: build/minagent-c build/libminagent.a build/sdk_host

build/minagent.o: main.c $(HEADERS) | build
	$(CC) $(CFLAGS) $(RELEASE) -c -o $@ main.c

build/libminagent.a: build/minagent.o
	$(AR) rcs $@ $<

build/minagent-c: cli.c build/libminagent.a | build
	$(CC) $(CFLAGS) $(RELEASE) -Wl,--gc-sections -s -o $@ cli.c build/libminagent.a $(LDLIBS)

build/sdk_host: examples/sdk_host.c agent.h build/libminagent.a | build
	$(CC) $(CFLAGS) $(RELEASE) -I. -Wl,--gc-sections -s -o $@ examples/sdk_host.c build/libminagent.a $(LDLIBS)

release: all

format:
	clang-format -i main.c cli.c $(HEADERS) examples/sdk_host.c

build:
	mkdir -p build

clean:
	rm -f build/minagent-c build/minagent.o build/libminagent.a build/sdk_host

.PHONY: all release format clean
