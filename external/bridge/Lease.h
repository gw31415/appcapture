#pragma once
#include <sys/file.h>
#include <sys/stat.h>
#include <pwd.h>
#include <unistd.h>
#include <string>

class DirectionLease {
    int fd = -1;
    std::string path;
public:
    DirectionLease() = default;
    DirectionLease(const DirectionLease&) = delete;
    ~DirectionLease() { release(); }
    void release() {
        if (fd >= 0) close(fd);
        fd = -1;
    }
    bool valid() const {
        struct stat a{}, b{};
        return fd >= 0 && !fstat(fd,&a) && !lstat(path.c_str(),&b) &&
               S_ISREG(a.st_mode) && a.st_nlink == 1 && a.st_uid == geteuid() &&
               (a.st_mode & 07777) == 0600 && a.st_dev == b.st_dev && a.st_ino == b.st_ino;
    }
    bool acquire(bool send) {
        if (fd >= 0 || geteuid() != getuid()) return false;
        passwd record{}, *user = nullptr;
        char buffer[16384];
        if (getpwuid_r(getuid(), &record, buffer, sizeof buffer, &user) || !user) return false;
        path = std::string(user->pw_dir) + "/Library/.dev.amas.clap.direction";
        fd = open(path.c_str(), O_RDWR|O_CREAT|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK,0600);
        if (!valid() || flock(fd,(send?LOCK_EX:LOCK_SH)|LOCK_NB) || !valid()) {
            release();
            return false;
        }
        return true;
    }
};
