#include "CStagefrightTerminal.h"

#include <crt_externs.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <termios.h>
#include <unistd.h>

int sf_send_terminal_descriptor(int socket, int descriptor) {
    char byte = 'T';
    struct iovec data = { &byte, 1 };
    union {
        struct cmsghdr alignment;
        unsigned char bytes[CMSG_SPACE(sizeof(int))];
    } control = {0};
    struct msghdr message = {0};
    message.msg_iov = &data;
    message.msg_iovlen = 1;
    message.msg_control = control.bytes;
    message.msg_controllen = sizeof(control.bytes);
    struct cmsghdr *header = CMSG_FIRSTHDR(&message);
    header->cmsg_len = CMSG_LEN(sizeof(int));
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    memcpy(CMSG_DATA(header), &descriptor, sizeof(descriptor));
    ssize_t count = sendmsg(socket, &message, 0);
    return count == 1 ? 0 : (count < 0 ? errno : EIO);
}

int sf_receive_terminal_descriptor(int socket, int *descriptor) {
    char byte;
    struct iovec data = { &byte, 1 };
    union {
        struct cmsghdr alignment;
        unsigned char bytes[CMSG_SPACE(sizeof(int) * 8)];
    } control = {0};
    struct msghdr message = {0};
    message.msg_iov = &data;
    message.msg_iovlen = 1;
    message.msg_control = control.bytes;
    message.msg_controllen = sizeof(control.bytes);
    ssize_t count = recvmsg(socket, &message, 0);
    if (count <= 0) return count < 0 ? errno : ECONNRESET;
    int received = -1;
    bool valid = count == 1 && byte == 'T' && !(message.msg_flags & MSG_CTRUNC);
    for (struct cmsghdr *header = CMSG_FIRSTHDR(&message); header; header = CMSG_NXTHDR(&message, header)) {
        if (header->cmsg_level != SOL_SOCKET || header->cmsg_type != SCM_RIGHTS || header->cmsg_len < CMSG_LEN(0)) {
            valid = false;
            continue;
        }
        size_t bytes = header->cmsg_len - CMSG_LEN(0);
        if (bytes != sizeof(int)) valid = false;
        for (size_t offset = 0; offset + sizeof(int) <= bytes; offset += sizeof(int)) {
            int fd;
            memcpy(&fd, (unsigned char *)CMSG_DATA(header) + offset, sizeof(fd));
            if (received < 0) received = fd;
            else {
                valid = false;
                close(fd);
            }
        }
    }
    if (!valid || received < 0) {
        if (received >= 0) close(received);
        return EPROTO;
    }
    if (fcntl(received, F_SETFD, FD_CLOEXEC) < 0) {
        int error = errno;
        close(received);
        return error;
    }
    *descriptor = received;
    return 0;
}

int sf_terminal_size(int descriptor, struct winsize *size) {
    return ioctl(descriptor, TIOCGWINSZ, size) == 0 ? 0 : errno;
}

static bool report_exec(int32_t status) {
    ssize_t count;
    do {
        count = write(3, &status, sizeof(status));
    } while (count < 0 && errno == EINTR);
    return count == sizeof(status);
}

static void exec_failed(int error) {
    report_exec(error);
    _exit(127);
}

static int verify_executable(const char *path, const char *expected) {
    struct stat info;
    if (stat(path, &info) < 0) return errno;
    char fingerprint[256];
    int count = snprintf(fingerprint, sizeof(fingerprint), "%jd:%ju:%ju:%jd:%jd:%jd:%jd:%jd",
        (intmax_t)info.st_dev, (uintmax_t)info.st_ino, (uintmax_t)info.st_mode, (intmax_t)info.st_size,
        (intmax_t)info.st_mtimespec.tv_sec, (intmax_t)info.st_mtimespec.tv_nsec,
        (intmax_t)info.st_ctimespec.tv_sec, (intmax_t)info.st_ctimespec.tv_nsec);
    if (count < 0 || (size_t)count >= sizeof(fingerprint) || strcmp(fingerprint, expected)) return ESTALE;
    return 0;
}

void sf_terminal_exec_if_requested(int argc, char *const argv[]) {
    if (argc < 2 || strcmp(argv[1], "--internal-terminal-exec") != 0) return;
    if (fcntl(3, F_SETFD, FD_CLOEXEC) < 0) exec_failed(errno);
    if (argc < 5 || argv[2][0] != '/') exec_failed(EINVAL);
    if (ioctl(STDIN_FILENO, TIOCSCTTY, 0) < 0) exec_failed(errno);
    if (tcsetpgrp(STDIN_FILENO, getpgrp()) < 0) exec_failed(errno);
    int error = verify_executable(argv[2], argv[3]);
    if (error) exec_failed(error);
    if (!report_exec(0)) _exit(127);
    execve(argv[2], argv + 4, *_NSGetEnviron());
    exec_failed(errno);
}

typedef struct {
    unsigned char bytes[16384];
    size_t offset;
    size_t count;
} Buffer;

static ssize_t fill_buffer(int descriptor, Buffer *buffer) {
    ssize_t count = read(descriptor, buffer->bytes, sizeof(buffer->bytes));
    if (count > 0) {
        buffer->offset = 0;
        buffer->count = (size_t)count;
    }
    return count;
}

static int drain_buffer(int descriptor, Buffer *buffer) {
    if (buffer->count == 0) return 0;
    ssize_t count = write(descriptor, buffer->bytes + buffer->offset, buffer->count);
    if (count > 0) {
        buffer->offset += (size_t)count;
        buffer->count -= (size_t)count;
        return 0;
    }
    return count < 0 ? errno : EIO;
}

static bool retryable(int error) {
    return error == EINTR || error == EAGAIN || error == EWOULDBLOCK;
}

static volatile sig_atomic_t relay_interrupted;

static void interrupt_relay(int signal_number) {
    relay_interrupted = signal_number;
}

static void update_size(int master, struct winsize *previous) {
    struct winsize size = {0};
    if (sf_terminal_size(STDIN_FILENO, &size) == 0 && memcmp(previous, &size, sizeof(size)) != 0) {
        if (ioctl(master, TIOCSWINSZ, &size) == 0) *previous = size;
    }
}

static int relay_bytes(int connection, int master) {
    Buffer to_command = {0}, to_terminal = {0};
    struct winsize previous = {0};
    bool master_closed = false;
    bool master_hung_up = false;
    while (!relay_interrupted) {
        update_size(master, &previous);
        if (master_closed && to_terminal.count == 0) return 0;
        short master_events = (to_terminal.count == 0 ? POLLIN : 0) | (!master_hung_up && to_command.count ? POLLOUT : 0);
        struct pollfd sockets[] = {
            { .fd = connection, .events = POLLIN },
            { .fd = master_closed || master_events == 0 ? -1 : master, .events = master_events },
            { .fd = STDIN_FILENO, .events = !master_closed && !master_hung_up && to_command.count == 0 ? POLLIN : 0 },
            { .fd = STDOUT_FILENO, .events = to_terminal.count ? POLLOUT : 0 },
        };
        int ready = poll(sockets, 4, 100);
        if (ready < 0) {
            if (errno == EINTR) continue;
            return errno;
        }
        if (sockets[0].revents) return ECONNRESET;
        if (sockets[1].revents & POLLNVAL) return EBADF;
        if (sockets[1].revents & (POLLHUP | POLLERR)) {
            master_hung_up = true;
            to_command.count = 0;
        }
        if ((sockets[1].revents & (POLLIN | POLLHUP | POLLERR)) && !master_closed && to_terminal.count == 0) {
            ssize_t count = fill_buffer(master, &to_terminal);
            if (count == 0 || (count < 0 && errno == EIO)) master_closed = true;
            else if (count < 0 && !retryable(errno)) return errno;
        }
        if ((sockets[1].revents & POLLOUT) && !master_closed && !master_hung_up) {
            int error = drain_buffer(master, &to_command);
            if (error == EIO) {
                master_hung_up = true;
                to_command.count = 0;
            } else if (error && !retryable(error)) return error;
        }
        if (sockets[2].revents & (POLLHUP | POLLERR | POLLNVAL)) return ECONNRESET;
        if ((sockets[2].revents & POLLIN) && !master_closed && !master_hung_up && to_command.count == 0) {
            ssize_t count = fill_buffer(STDIN_FILENO, &to_command);
            if (count == 0) return ECONNRESET;
            if (count < 0 && !retryable(errno)) return errno;
        }
        if (sockets[3].revents & (POLLHUP | POLLERR | POLLNVAL)) return ECONNRESET;
        if (sockets[3].revents & POLLOUT) {
            int error = drain_buffer(STDOUT_FILENO, &to_terminal);
            if (error && !retryable(error)) return error;
        }
    }
    return EINTR;
}

static int send_relay_event(int connection, char event) {
    while (!relay_interrupted) {
        ssize_t count = send(connection, &event, 1, 0);
        if (count == 1) return 0;
        if (count == 0) return EIO;
        if (errno == EINTR) continue;
        if (!retryable(errno)) return errno;
        struct pollfd ready = { .fd = connection, .events = POLLOUT };
        int status = poll(&ready, 1, 1000);
        if (status == 0) return ETIMEDOUT;
        if (status < 0 && errno != EINTR) return errno;
        if (ready.revents & (POLLERR | POLLHUP | POLLNVAL)) return ECONNRESET;
    }
    return EINTR;
}

int sf_relay_terminal(int connection, int master) {
    struct termios original;
    if (tcgetattr(STDIN_FILENO, &original) < 0 || !isatty(STDOUT_FILENO)) return ENOTTY;
    if (tcgetpgrp(STDIN_FILENO) != getpgrp()) return EPERM;
    int signals[] = { SIGHUP, SIGINT, SIGTERM, SIGQUIT };
    struct sigaction previous[4], action = {0};
    action.sa_handler = interrupt_relay;
    sigemptyset(&action.sa_mask);
    relay_interrupted = 0;
    int installed = 0;
    int error = 0;
    for (; installed < 4; installed++) {
        if (sigaction(signals[installed], &action, &previous[installed]) < 0) {
            error = errno;
            break;
        }
    }
    int descriptors[] = { STDIN_FILENO, STDOUT_FILENO, master };
    int flags[3];
    for (int i = 0; i < 3; i++) flags[i] = fcntl(descriptors[i], F_GETFL);
    int configured = 0;
    while (!error && configured < 3) {
        if (flags[configured] < 0 || fcntl(descriptors[configured], F_SETFL, flags[configured] | O_NONBLOCK) < 0) {
            error = errno;
            break;
        }
        configured++;
    }
    struct termios raw = original;
    cfmakeraw(&raw);
    if (!error) {
        if (tcsetattr(STDIN_FILENO, TCSANOW, &raw) < 0) error = errno;
        else {
            error = send_relay_event(connection, 'R');
            if (!error) error = relay_bytes(connection, master);
            tcsetattr(STDIN_FILENO, TCSANOW, &original);
        }
    }
    if (!error) error = send_relay_event(connection, 'D');
    for (int i = 0; i < configured; i++) fcntl(descriptors[i], F_SETFL, flags[i]);
    for (int i = 0; i < installed; i++) sigaction(signals[i], &previous[i], NULL);
    return error;
}
