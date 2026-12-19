#ifndef CSTAGEFRIGHT_TERMINAL_H
#define CSTAGEFRIGHT_TERMINAL_H

#include <sys/ioctl.h>

int sf_send_terminal_descriptor(int socket, int descriptor);
int sf_receive_terminal_descriptor(int socket, int *descriptor);
int sf_terminal_size(int descriptor, struct winsize *size);
int sf_relay_terminal(int connection, int master);
void sf_terminal_exec_if_requested(int argc, char *const argv[]);

#endif
