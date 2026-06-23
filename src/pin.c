#include <stdio.h>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <linux/types.h>
/* F2FS_IOC_SET_PIN_FILE = _IOW(0xf5, 13, __u32) */
#define F2FS_IOC_SET_PIN_FILE _IOW(0xf5, 13, __u32)
int main(int argc, char **argv) {
  if (argc < 2) { fprintf(stderr, "usage: pinhelper <file>\n"); return 2; }
  int fd = open(argv[1], O_RDWR);
  if (fd < 0) { perror("open"); return 1; }
  /* Pin must be set on a zero-length file before allocation. */
  if (ftruncate(fd, 0) < 0) { perror("ftruncate"); close(fd); return 1; }
  __u32 set = 1;
  if (ioctl(fd, F2FS_IOC_SET_PIN_FILE, &set) < 0) { perror("ioctl pin"); close(fd); return 1; }
  printf("pinned ok\n");
  close(fd);
  return 0;
}
