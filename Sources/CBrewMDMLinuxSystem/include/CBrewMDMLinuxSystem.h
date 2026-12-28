// The Linux calls that Swift cannot import: variadic calls, recent socket options, Landlock and seccomp.
// Every function returns -1 on failure unless its comment says otherwise.
#ifndef CBREWMDM_LINUX_SYSTEM_H
#define CBREWMDM_LINUX_SYSTEM_H

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

int brewmdm_listen(const char *path);
int brewmdm_connect(const char *path);
int brewmdm_connect_with_sender_credentials(const char *path);
int brewmdm_accept(int listener);

// The credentials of the process that connected, and a pidfd for that same process.
int brewmdm_peer(int connection, uint32_t *user, int32_t *process, int *pidfd);
// 1 when the process has exited, 0 while it lives.
int brewmdm_has_exited(int pidfd);

// Receives one message and returns its full length, which is over `capacity` when it did not fit.
ssize_t brewmdm_receive(int connection, void *buffer, size_t capacity, int timeout_milliseconds);
// Receives one message together with the kernel-verified credentials and pidfd of the sending process.
ssize_t brewmdm_receive_with_sender(
    int connection, void *buffer, size_t capacity, int timeout_milliseconds,
    uint32_t *user, int32_t *process, int *pidfd);
int brewmdm_send(int connection, const void *bytes, size_t count);

int brewmdm_rename_without_replacing(int directory, const char *from, const char *to);
// 1 for yes, 0 for no.
int brewmdm_is_procfs(const char *path);
int brewmdm_has_securityfs(void);
int brewmdm_is_persistent_filesystem(int descriptor);

// Time since boot in the unit of a process's start time in /proc/<pid>/stat. 0 on failure.
uint64_t brewmdm_boot_ticks(void);

// Sends READY=1 to the service manager.
int brewmdm_notify_ready(void);

// Keeps this process's memory out of crash images, whatever the machine does with them, and away from
// debuggers of its own account.
int brewmdm_protect_memory(void);

// Leaves this thread able to open only procfs for reading and files in the two directories.
int brewmdm_restrict_files(const char *state_directory, const char *runtime_directory);
// Refuses new programs, outgoing connections and access to other processes, on every thread. With
// `serving` it also refuses new sockets and any message sent to a named address.
int brewmdm_restrict_calls(int serving);

// 1 when the kernel protected this process from its own account while it started, 0 when it did not.
// Ask before brewmdm_protect_memory, which hides the answer.
int brewmdm_started_protected(void);
// Refuses new programs and access to other processes, on every thread. It still allows connections.
int brewmdm_refuse_programs(void);

#endif
