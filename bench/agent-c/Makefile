CC      = gcc
WARN    = -Wall -Wextra -Wconversion -Wshadow
CFLAGS  = -O2 -std=gnu17 -pthread $(WARN) $(shell pkg-config --cflags openssl jansson libnghttp2)
LDLIBS  = $(shell pkg-config --libs openssl jansson libnghttp2)
RELEASE = -Oz -flto -ffunction-sections -fdata-sections

minagent-c: main.c
	$(CC) $(CFLAGS) -o $@ main.c $(LDLIBS)

release: main.c
	$(CC) $(CFLAGS) $(RELEASE) -Wl,--gc-sections -s -o minagent-c main.c $(LDLIBS)

test: main.c
	$(CC) -DTEST $(CFLAGS) -o test-c main.c $(LDLIBS)
	./test-c

format:
	clang-format -i main.c

clean:
	rm -f minagent-c test-c

.PHONY: release test format clean
