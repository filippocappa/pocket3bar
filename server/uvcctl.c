// Minimal UVC control get/set for the DJI Osmo Pocket 3 via IOKit (no device open needed for EP0 requests).
//
//   uvcctl get <req hex> <entity> <selector> <len>     one request, then exit
//   uvcctl set <entity> <selector> <hexbytes>
//   uvcctl info                                        USB release number (tracks firmware)
//   uvcctl serve                                       one request per stdin line (same words
//                                                      as above), one reply line each; finds
//                                                      the camera once, again after an error
// Replies: the returned bytes as hex (empty line for a set), or "ERR <reason>".
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <IOKit/IOCFPlugIn.h>

static IOUSBDeviceInterface **dev;

static void close_dev(void) {
    if (dev) { (*dev)->Release(dev); dev = NULL; }
}

static const char *open_dev(void) {
    if (dev) return NULL;
    CFMutableDictionaryRef m = IOServiceMatching("IOUSBHostDevice");
    int vid = 0x2ca3, pid = 0x0023;
    CFNumberRef v = CFNumberCreate(NULL, kCFNumberIntType, &vid), p = CFNumberCreate(NULL, kCFNumberIntType, &pid);
    CFDictionarySetValue(m, CFSTR("idVendor"), v);
    CFDictionarySetValue(m, CFSTR("idProduct"), p);
    CFRelease(v); CFRelease(p);
    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, m);   // consumes m
    if (!svc) return "camera not found";
    IOCFPlugInInterface **plug; SInt32 score;
    kern_return_t kr = IOCreatePlugInInterfaceForService(svc, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plug, &score);
    IOObjectRelease(svc);
    if (kr || !plug) return "plugin failed";
    (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (LPVOID *)&dev);
    (*plug)->Release(plug);
    return dev ? NULL : "no device interface";
}

// Parse a whole word as a number in [lo, hi]; -1 if it isn't one.
static long number(const char *s, int base, long lo, long hi) {
    char *end;
    long v = strtol(s, &end, base);
    return (*s && !*end && v >= lo && v <= hi) ? v : -1;
}

// Decode hex into buf (at most cap bytes); -1 if it's odd-length, too long or not hex.
static long hexbytes(const char *s, unsigned char *buf, size_t cap) {
    size_t len = strlen(s);
    if (len == 0 || len % 2 || len / 2 > cap) return -1;
    for (size_t i = 0; i < len; i++) if (!strchr("0123456789abcdefABCDEF", s[i])) return -1;
    for (size_t i = 0; i < len / 2; i++) sscanf(s + 2 * i, "%2hhx", &buf[i]);
    return (long)(len / 2);
}

// Run one request given as words (get/set ...); print the reply line. Returns 0 on success.
static int request(int argc, char **argv) {
    IOUSBDevRequest r; unsigned char buf[64] = {0};
    long req, ent, sel, n;
    if (argc == 5 && !strcmp(argv[0], "get")) {
        if ((req = number(argv[1], 16, 0x80, 0xff)) < 0 || (ent = number(argv[2], 10, 0, 255)) < 0 ||
            (sel = number(argv[3], 10, 0, 255)) < 0 || (n = number(argv[4], 10, 1, sizeof buf)) < 0) {
            printf("ERR bad args\n"); return 1;
        }
        r.bmRequestType = 0xA1; r.bRequest = req;
    } else if (argc == 4 && !strcmp(argv[0], "set")) {
        if ((ent = number(argv[1], 10, 0, 255)) < 0 || (sel = number(argv[2], 10, 0, 255)) < 0 ||
            (n = hexbytes(argv[3], buf, sizeof buf)) < 0) {
            printf("ERR bad args\n"); return 1;
        }
        r.bmRequestType = 0x21; r.bRequest = 0x01;   // SET_CUR
    } else if (argc == 1 && !strcmp(argv[0], "info")) {
        // USB device release number (bcdDevice): changes with the camera's firmware.
        const char *why = open_dev();
        if (why) { printf("ERR %s\n", why); return 2; }
        UInt16 bcd = 0;
        IOReturn kr = (*dev)->GetDeviceReleaseNumber(dev, &bcd);
        if (kr) { printf("ERR 0x%08x\n", kr); close_dev(); return 3; }
        printf("%04x\n", bcd);
        return 0;
    } else { printf("ERR bad args\n"); return 1; }
    r.wValue = sel << 8; r.wIndex = ent << 8; r.wLength = n;
    const char *why = open_dev();
    if (why) { printf("ERR %s\n", why); return 2; }
    r.pData = buf;
    IOReturn kr = (*dev)->DeviceRequest(dev, &r);
    if (kr) {
        printf("ERR 0x%08x\n", kr);
        close_dev();   // the camera may have gone away; find it again next time
        return 3;
    }
    for (UInt32 i = 0; i < r.wLenDone; i++) printf("%02x", buf[i]);
    printf("\n");
    return 0;
}

static int serve(void) {
    char line[512];
    while (fgets(line, sizeof line, stdin)) {
        if (!strchr(line, '\n') && !feof(stdin)) {   // too long: skip the rest, reply once
            int c;
            while ((c = getchar()) != '\n' && c != EOF) {}
            printf("ERR bad args\n"); fflush(stdout);
            continue;
        }
        char *words[8]; int n = 0;
        for (char *w = strtok(line, " \t\r\n"); w && n < 8; w = strtok(NULL, " \t\r\n")) words[n++] = w;
        if (n) request(n, words);
        else printf("ERR bad args\n");
        fflush(stdout);
    }
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "serve")) return serve();
    if (argc < 2) { fprintf(stderr, "usage: uvcctl get REQ ENTITY SEL LEN | set ENTITY SEL HEX | info | serve\n"); return 1; }
    return request(argc - 1, argv + 1);
}
