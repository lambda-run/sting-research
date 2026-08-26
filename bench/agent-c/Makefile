CC      = gcc
CFLAGS  = -O2 -Wall -Wextra $(shell pkg-config --cflags openssl jansson)
LDLIBS  = $(shell pkg-config --libs openssl jansson)

minagent-c: main.c
	$(CC) $(CFLAGS) -o $@ main.c $(LDLIBS)

test: main.c
	$(CC) -DTEST $(CFLAGS) -o test-c main.c $(LDLIBS)
	./test-c

clean:
	rm -f minagent-c test-c

.PHONY: test clean
