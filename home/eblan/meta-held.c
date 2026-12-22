// Проверяет, какие именно физические клавиши Super зажаты (Left/Right Meta).
// Читает состояние клавиш через EVIOCGKEY у /dev/input/event* — это нужно,
// чтобы Mod+колесо виртуально отпускало и возвращало ровно ту клавишу Super,
// которая зажата у пользователя (левый 125 или правый 134), и не оставляло
// залипший Super. Виртуальная клавиатура ydotool (uinput) пропускается.
// Печатает: "left", "right", "both" или "none". Пользователь должен быть в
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
    int left = 0;
    int right = 0;
    int opened = 0;
    int readable = 0;
    glob_t g;

    if (glob("/dev/input/event*", 0, NULL, &g) == 0) {
        for (size_t i = 0; i < g.gl_pathc; i++) {
            int fd = open(g.gl_pathv[i], O_RDONLY | O_NONBLOCK | O_CLOEXEC);
            if (fd < 0)
                continue;
            opened++;

            if (is_ydotool_device(fd)) {
                close(fd);
                continue;
            }

            unsigned long keys[(KEY_MAX + BITS_PER_LONG) / BITS_PER_LONG];
            memset(keys, 0, sizeof(keys));

            if (ioctl(fd, EVIOCGKEY(sizeof(keys)), keys) >= 0) {
                readable++;
                if (test_bit(keys, KEY_LEFTMETA))
                    left = 1;
                if (test_bit(keys, KEY_RIGHTMETA))
                    right = 1;
            }
            close(fd);
        }
        globfree(&g);
    }

    if (opened == 0 || readable == 0) {
        // Нет доступа к /dev/input/event* (нужна группа input) или устройств нет.
        puts("error");
        return 0;
    }

    if (left && right)
        puts("both");
    else if (left)
        puts("left");
    else if (right)
        puts("right");
    else
        puts("none");
    return 0;
}
