// What bionic lacks on Android 4.1 to 4.4 (API 16 to 20) and a library built for API 21 imports.
// Linked into the 32-bit libraries only, hidden: .NET for Android starts at API 21, but Xamarin.Android
// runs netstandard2.0 libraries on armeabi-v7a and x86 from API 16.
#undef _FORTIFY_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <link.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define HIDDEN __attribute__((visibility("hidden")))

HIDDEN void *__memcpy_chk(void *d, const void *s, size_t n, size_t room) { if (n > room) abort(); return memcpy(d, s, n); }
HIDDEN void *__memset_chk(void *d, int c, size_t n, size_t room) { if (n > room) abort(); return memset(d, c, n); }
HIDDEN size_t __strlen_chk(const char *s, size_t room) { size_t n = strlen(s); if (n >= room) abort(); return n; }
HIDDEN ssize_t __read_chk(int fd, void *d, size_t n, size_t room) { if (n > room) abort(); return read(fd, d, n); }
HIDDEN int __open_2(const char *path, int flags) { return open(path, flags, 0); }
HIDDEN int __vsnprintf_chk(char *d, size_t n, int f, size_t room, const char *format, va_list a) {
    if (n > room) abort();
    return vsnprintf(d, n, format, a);
}

// Keeps the message in the crash report where the system takes it (API 21).
HIDDEN void android_set_abort_message(const char *message) {
    void (*real)(const char *) = (void (*)(const char *))dlsym(RTLD_DEFAULT, "android_set_abort_message");
    if (real) real(message);
}

#ifdef __arm__
// API 18. BoringSSL picks NEON and the AES instructions with it.
HIDDEN unsigned long getauxval(unsigned long type) {
    unsigned long pair[2], value = 0;
    int fd = open("/proc/self/auxv", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    while (read(fd, pair, sizeof pair) == sizeof pair && pair[0] != 0)
        if (pair[0] == type) { value = pair[1]; break; }
    close(fd);
    return value;
}

// API 21. Only Rust's backtraces use it: ARM unwinds with dl_unwind_find_exidx.
HIDDEN int dl_iterate_phdr(int (*each)(struct dl_phdr_info *, size_t, void *), void *data) {
    int (*real)(int (*)(struct dl_phdr_info *, size_t, void *), void *) =
        (int (*)(int (*)(struct dl_phdr_info *, size_t, void *), void *))dlsym(RTLD_DEFAULT, "dl_iterate_phdr");
    return real ? real(each, data) : 0;
}
#endif
