// Проверяет, зажат ли физически Super (Left/Right Meta) на самом деле.
// Читает состояние клавиш через EVIOCGKEY у /dev/input/event* — это нужно,
// чтобы Mod+колесо не оставляло виртуально зажатый Super, если пользователь
// отпустил Win раньше, чем приложение получило наши клавиши.
// Виртуальная клавиатура ydotool (uinput) пропускается: иначе она сама
// показывала бы Super зажатым после того, как мы его виртуально нажали.
// Печатает "1" (зажат) или "0" (не зажат). Пользователь должен быть в
// группе input (у eblan она уже есть).
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <linux/input.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#define BITS_PER_LONG (8 * sizeof(unsigned long))

static int test_bit(const unsigned long *bits, int bit)
{
    return (bits[bit / BITS_PER_LONG] >> (bit % BITS_PER_LONG)) & 1UL;
}

// Устройство, созданное самим ydotool (uinput), не считаем физическим.
static int is_ydotool_device(int fd)
{
    char name[256];
    struct input_id id;

    memset(name, 0, sizeof(name));
    if (ioctl(fd, EVIOCGNAME(sizeof(name) - 1), name) >= 0) {
        if (strstr(name, "ydotool"))
            return 1;
    }

    memset(&id, 0, sizeof(id));
    if (ioctl(fd, EVIOCGID, &id) >= 0) {
        // ydotoold: bustype=BUS_VIRTUAL, vendor=0x2333, product=0x6666.
        if (id.vendor == 0x2333 && id.product == 0x6666)
            return 1;
    }
    return 0;
}

int main(void)
{
    int held = 0;
    glob_t g;

    if (glob("/dev/input/event*", 0, NULL, &g) == 0) {
        for (size_t i = 0; i < g.gl_pathc; i++) {
            int fd = open(g.gl_pathv[i], O_RDONLY | O_NONBLOCK | O_CLOEXEC);
            if (fd < 0)
                continue;

            if (is_ydotool_device(fd)) {
                close(fd);
                continue;
            }

            unsigned long keys[(KEY_MAX + BITS_PER_LONG) / BITS_PER_LONG];
            memset(keys, 0, sizeof(keys));

            if (ioctl(fd, EVIOCGKEY(sizeof(keys)), keys) >= 0) {
                if (test_bit(keys, KEY_LEFTMETA) ||
                    test_bit(keys, KEY_RIGHTMETA)) {
                    held = 1;
                }
            }
            close(fd);
        }
        globfree(&g);
    }

    printf("%d\n", held);
    return 0;
}
