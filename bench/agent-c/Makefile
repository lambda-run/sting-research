CC      = gcc
WARN    = -Wall -Wextra -Wconversion -Wshadow
CFLAGS  = -O2 -std=gnu17 -pthread $(WARN) $(shell pkg-config --cflags openssl jansson)
LDLIBS  = $(shell pkg-config --libs openssl jansson)

minagent-c: main.c
	$(CC) $(CFLAGS) -o $@ main.c $(LDLIBS)

test: main.c
	$(CC) -DTEST $(CFLAGS) -o test-c main.c $(LDLIBS)
	./test-c

format:
	clang-format -i main.c

clean:
	rm -f minagent-c test-c

.PHONY: test format clean
