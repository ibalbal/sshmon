//go:build darwin && !ios && cgo

package netd

/*
#cgo LDFLAGS: -framework IOKit -framework CoreFoundation

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <uuid/uuid.h>

#ifndef kIOMainPortDefault
#define kIOMainPortDefault 0
#endif

static int darwin_read_platform_uuid(char *buf, size_t bufLen) {
	if (buf == NULL || bufLen < 2) {
		return -1;
	}
	buf[0] = '\0';
	CFMutableDictionaryRef matching = IOServiceMatching("IOPlatformExpertDevice");
	if (matching == NULL) {
		return -1;
	}
	io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, matching);
	if (service == 0) {
		return -1;
	}
	CFTypeRef uuidProp = IORegistryEntryCreateCFProperty(
		service,
		CFSTR("IOPlatformUUID"),
		kCFAllocatorDefault,
		0
	);
	IOObjectRelease(service);
	if (uuidProp == NULL) {
		return -1;
	}
	int ok = -1;
	if (CFGetTypeID(uuidProp) == CFStringGetTypeID()) {
		if (CFStringGetCString((CFStringRef)uuidProp, buf, (CFIndex)bufLen, kCFStringEncodingUTF8)) {
			ok = 0;
		}
	}
	CFRelease(uuidProp);
	return ok;
}

static int darwin_read_host_uuid_fallback(char *buf, size_t bufLen) {
	if (buf == NULL || bufLen < 37) {
		return -1;
	}
	buf[0] = '\0';
	uuid_t raw;
	memset(raw, 0, sizeof(raw));
	struct timespec ts;
	ts.tv_sec = 0;
	ts.tv_nsec = 250000000;
	if (gethostuuid(raw, &ts) != 0) {
		return -1;
	}
	int n = snprintf(
		buf,
		bufLen,
		"%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
		raw[0], raw[1], raw[2], raw[3],
		raw[4], raw[5],
		raw[6], raw[7],
		raw[8], raw[9],
		raw[10], raw[11], raw[12], raw[13], raw[14], raw[15]
	);
	return (n == 36) ? 0 : -1;
}
*/
import "C"

import "strings"

func readHardwareMachineID() string {
	var buf [128]C.char
	if C.darwin_read_platform_uuid(&buf[0], C.size_t(len(buf))) == 0 {
		if s := strings.TrimSpace(C.GoString(&buf[0])); s != "" {
			return s
		}
	}
	if C.darwin_read_host_uuid_fallback(&buf[0], C.size_t(len(buf))) == 0 {
		return strings.TrimSpace(C.GoString(&buf[0]))
	}
	return ""
}
