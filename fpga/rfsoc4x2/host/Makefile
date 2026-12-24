# On the board: make
CFLAGS ?= -O2 -Wall -Wextra
rv64host: rv64host.c platform_arm.c platform.h programs.h
	$(CC) $(CFLAGS) -o $@ rv64host.c platform_arm.c
clean:
	rm -f rv64host
.PHONY: clean
