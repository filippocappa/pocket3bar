// Minimal UVC control get/set for the DJI Osmo Pocket 3 via IOKit (no device open needed for EP0 requests).
//
//   uvcctl get <req hex> <entity> <selector> <len>     one request, then exit
//   uvcctl set <entity> <selector> <hexbytes>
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

// Run one request given as words (get/set ...); print the reply line. Returns 0 on success.
static int request(int argc, char **argv) {
    IOUSBDevRequest r; unsigned char buf[64] = {0};
    if (argc == 5 && !strcmp(argv[0], "get")) {
        r.bmRequestType = 0xA1; r.bRequest = strtol(argv[1], 0, 16);
        r.wValue = atoi(argv[3]) << 8; r.wIndex = atoi(argv[2]) << 8; r.wLength = atoi(argv[4]);
    } else if (argc == 4 && !strcmp(argv[0], "set")) {
        size_t n = strlen(argv[3]) / 2;
        for (size_t i = 0; i < n; i++) sscanf(argv[3] + 2 * i, "%2hhx", &buf[i]);
        r.bmRequestType = 0x21; r.bRequest = 0x01;
        r.wValue = atoi(argv[2]) << 8; r.wIndex = atoi(argv[1]) << 8; r.wLength = n;
    } else { printf("ERR bad args\n"); return 1; }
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
    if (argc < 2) { fprintf(stderr, "usage: uvcctl get REQ ENTITY SEL LEN | set ENTITY SEL HEX | serve\n"); return 1; }
    return request(argc - 1, argv + 1);
}
