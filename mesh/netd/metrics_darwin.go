//go:build darwin && !ios && cgo

package netd

/*
#cgo LDFLAGS: -framework IOKit -framework CoreFoundation

#include <stdlib.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <math.h>
#include <dlfcn.h>
#include <pthread.h>
#include <sys/types.h>
#include <sys/sysctl.h>
#include <sys/socket.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/if_var.h>
#include <net/route.h>
#include <mach/mach.h>
#include <mach/mach_init.h>
#include <mach/mach_host.h>
#include <mach/mach_port.h>
#include <mach/processor_info.h>
#include <mach/host_info.h>
#include <mach/vm_map.h>
#include <mach/vm_statistics.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>

#ifndef kIOMainPortDefault
#define kIOMainPortDefault 0
#endif

static int darwin_sysctl_u64(const char *name, uint64_t *out) {
	uint64_t v64 = 0;
	size_t sz = sizeof(v64);
	if (sysctlbyname(name, &v64, &sz, NULL, 0) == 0) {
		if (sz == sizeof(uint64_t)) {
			*out = v64;
			return 0;
		}
		if (sz == sizeof(uint32_t)) {
			uint32_t v32 = 0;
			memcpy(&v32, &v64, sizeof(v32));
			*out = (uint64_t)v32;
			return 0;
		}
	}
	uint32_t v32 = 0;
	sz = sizeof(v32);
	if (sysctlbyname(name, &v32, &sz, NULL, 0) == 0 && sz == sizeof(v32)) {
		*out = (uint64_t)v32;
		return 0;
	}
	return -1;
}

static int darwin_sysctl_i32(const char *name, int32_t *out) {
	int32_t v32 = 0;
	size_t sz = sizeof(v32);
	if (sysctlbyname(name, &v32, &sz, NULL, 0) == 0 && sz == sizeof(v32)) {
		*out = v32;
		return 0;
	}
	int64_t v64 = 0;
	sz = sizeof(v64);
	if (sysctlbyname(name, &v64, &sz, NULL, 0) == 0 && sz == sizeof(v64)) {
		*out = (int32_t)v64;
		return 0;
	}
	return -1;
}

static int darwin_read_vm_stat64(
	uint64_t *free_pages,
	uint64_t *inactive_pages,
	uint64_t *spec_pages,
	uint64_t *external_pages
) {
	vm_statistics64_data_t vmstat;
	memset(&vmstat, 0, sizeof(vmstat));
	mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
	mach_port_t host = mach_host_self();
	kern_return_t kr = host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vmstat, &count);
	mach_port_deallocate(mach_task_self_, host);
	if (kr != KERN_SUCCESS) {
		return -1;
	}
	uint64_t raw_free = (uint64_t)vmstat.free_count;
	uint64_t spec = (uint64_t)vmstat.speculative_count;
	// In XNU vm_statistics64, free_count already includes speculative_count.
	// Returning non-speculative free + speculative separately matches vm_stat CLI semantics
	// so (free_pages + inactive_pages + spec_pages) equals exact available pages.
	if (raw_free >= spec) {
		*free_pages = raw_free - spec;
	} else {
		*free_pages = raw_free;
		spec = 0;
	}
	*inactive_pages = (uint64_t)vmstat.inactive_count;
	*spec_pages = spec;
	*external_pages = (uint64_t)vmstat.external_page_count;
	return 0;
}

static int darwin_read_swap_kb(uint64_t *total_kb, uint64_t *free_kb) {
	struct xsw_usage xsw;
	memset(&xsw, 0, sizeof(xsw));
	size_t sz = sizeof(xsw);
	if (sysctlbyname("vm.swapusage", &xsw, &sz, NULL, 0) != 0 || sz < sizeof(xsw)) {
		*total_kb = 0;
		*free_kb = 0;
		return -1;
	}
	*total_kb = (uint64_t)(xsw.xsu_total / 1024ULL);
	*free_kb = (uint64_t)(xsw.xsu_avail / 1024ULL);
	return 0;
}

typedef struct {
	char     name[32];
	uint64_t ibytes;
	uint64_t ipackets;
	uint64_t ierrors;
	uint64_t obytes;
	uint64_t opackets;
	uint64_t oerrors;
} darwin_ifstat_t;

static int darwin_ifstat_seen(const darwin_ifstat_t *arr, int cnt, const char *name) {
	for (int i = 0; i < cnt; i++) {
		if (strcmp(arr[i].name, name) == 0) {
			return 1;
		}
	}
	return 0;
}

static int darwin_collect_ifstats_fallback(darwin_ifstat_t **out_arr, int *out_count) {
	*out_arr = NULL;
	*out_count = 0;

	struct ifaddrs *ifap = NULL;
	if (getifaddrs(&ifap) != 0 || ifap == NULL) {
		return -1;
	}

	int cap = 0;
	for (struct ifaddrs *ifa = ifap; ifa != NULL; ifa = ifa->ifa_next) {
		if (ifa->ifa_name != NULL &&
		    ifa->ifa_addr != NULL &&
		    ifa->ifa_addr->sa_family == AF_LINK &&
		    ifa->ifa_data != NULL &&
		    (ifa->ifa_flags & IFF_UP) != 0 &&
		    (ifa->ifa_flags & IFF_LOOPBACK) == 0 &&
		    strncmp(ifa->ifa_name, "lo", 2) != 0) {
			cap++;
		}
	}
	if (cap == 0) {
		freeifaddrs(ifap);
		return 0;
	}

	darwin_ifstat_t *arr = (darwin_ifstat_t *)calloc((size_t)cap, sizeof(darwin_ifstat_t));
	if (arr == NULL) {
		freeifaddrs(ifap);
		return -1;
	}

	int idx = 0;
	for (struct ifaddrs *ifa = ifap; ifa != NULL && idx < cap; ifa = ifa->ifa_next) {
		if (ifa->ifa_name == NULL ||
		    ifa->ifa_addr == NULL ||
		    ifa->ifa_addr->sa_family != AF_LINK ||
		    ifa->ifa_data == NULL ||
		    (ifa->ifa_flags & IFF_UP) == 0 ||
		    (ifa->ifa_flags & IFF_LOOPBACK) != 0 ||
		    strncmp(ifa->ifa_name, "lo", 2) == 0) {
			continue;
		}

		char name[32];
		strncpy(name, ifa->ifa_name, sizeof(name) - 1);
		name[sizeof(name) - 1] = '\0';
		if (name[0] == '\0' || darwin_ifstat_seen(arr, idx, name)) {
			continue;
		}

		const struct if_data *ifd = (const struct if_data *)ifa->ifa_data;
		memcpy(arr[idx].name, name, sizeof(name));
		arr[idx].ibytes = (uint64_t)ifd->ifi_ibytes;
		arr[idx].ipackets = (uint64_t)ifd->ifi_ipackets;
		arr[idx].ierrors = (uint64_t)ifd->ifi_ierrors;
		arr[idx].obytes = (uint64_t)ifd->ifi_obytes;
		arr[idx].opackets = (uint64_t)ifd->ifi_opackets;
		arr[idx].oerrors = (uint64_t)ifd->ifi_oerrors;
		idx++;
	}

	freeifaddrs(ifap);

	if (idx == 0) {
		free(arr);
		return 0;
	}
	*out_arr = arr;
	*out_count = idx;
	return 0;
}

static int darwin_collect_ifstats(darwin_ifstat_t **out_arr, int *out_count) {
	*out_arr = NULL;
	*out_count = 0;

	int mib[6] = { CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0 };
	size_t needed = 0;
	if (sysctl(mib, 6, NULL, &needed, NULL, 0) < 0) {
		return darwin_collect_ifstats_fallback(out_arr, out_count);
	}
	if (needed == 0) {
		return 0;
	}

	uint8_t *rtbuf = NULL;
	int fetched = 0;
	for (int attempt = 0; attempt < 2; attempt++) {
		size_t alloc_sz = needed + (needed >> 2) + 4096;
		rtbuf = (uint8_t *)malloc(alloc_sz);
		if (rtbuf == NULL) {
			return -1;
		}
		size_t actual = alloc_sz;
		errno = 0;
		if (sysctl(mib, 6, rtbuf, &actual, NULL, 0) == 0) {
			needed = actual;
			fetched = 1;
			break;
		}
		int saved_err = errno;
		free(rtbuf);
		rtbuf = NULL;
		if (saved_err == ENOMEM && attempt == 0) {
			needed = 0;
			if (sysctl(mib, 6, NULL, &needed, NULL, 0) < 0) {
				return darwin_collect_ifstats_fallback(out_arr, out_count);
			}
			if (needed == 0) {
				return 0;
			}
			continue;
		}
		return darwin_collect_ifstats_fallback(out_arr, out_count);
	}
	if (!fetched || rtbuf == NULL) {
		if (rtbuf != NULL) {
			free(rtbuf);
		}
		return darwin_collect_ifstats_fallback(out_arr, out_count);
	}

	int cap = 16;
	int cnt = 0;
	darwin_ifstat_t *arr = (darwin_ifstat_t *)calloc((size_t)cap, sizeof(darwin_ifstat_t));
	if (arr == NULL) {
		free(rtbuf);
		return -1;
	}

	const size_t min_hdr_sz = offsetof(struct if_msghdr, ifm_addrs);
	size_t offset = 0;
	while (offset + min_hdr_sz <= needed) {
		const struct if_msghdr *ifm = (const struct if_msghdr *)(rtbuf + offset);
		size_t msglen = (size_t)ifm->ifm_msglen;
		if (msglen < min_hdr_sz || offset + msglen > needed) {
			break;
		}
		offset += msglen;

		if (ifm->ifm_version != RTM_VERSION ||
		    ifm->ifm_type != RTM_IFINFO2 ||
		    msglen < sizeof(struct if_msghdr2)) {
			continue;
		}

		const struct if_msghdr2 *ifm2 = (const struct if_msghdr2 *)ifm;
		if ((ifm2->ifm_flags & IFF_UP) == 0 || (ifm2->ifm_flags & IFF_LOOPBACK) != 0) {
			continue;
		}
		if ((ifm2->ifm_addrs & RTA_IFP) == 0) {
			continue;
		}
		if (sizeof(struct if_msghdr2) + offsetof(struct sockaddr_dl, sdl_data) > msglen) {
			continue;
		}

		const struct sockaddr_dl *sdl = (const struct sockaddr_dl *)((const char *)ifm2 + sizeof(struct if_msghdr2));
		if (sdl->sdl_family != AF_LINK || sdl->sdl_nlen == 0) {
			continue;
		}
		size_t raw_nlen = (size_t)sdl->sdl_nlen;
		if (sizeof(struct if_msghdr2) + offsetof(struct sockaddr_dl, sdl_data) + raw_nlen > msglen) {
			continue;
		}

		darwin_ifstat_t tmp;
		memset(&tmp, 0, sizeof(tmp));
		size_t name_len = raw_nlen;
		if (name_len > sizeof(tmp.name) - 1) {
			name_len = sizeof(tmp.name) - 1;
		}
		memcpy(tmp.name, sdl->sdl_data, name_len);
		tmp.name[name_len] = '\0';

		if (tmp.name[0] == '\0' ||
		    strncmp(tmp.name, "lo", 2) == 0 ||
		    darwin_ifstat_seen(arr, cnt, tmp.name)) {
			continue;
		}

		if (cnt >= cap) {
			int next_cap = cap * 2;
			darwin_ifstat_t *grown = (darwin_ifstat_t *)realloc(arr, (size_t)next_cap * sizeof(darwin_ifstat_t));
			if (grown == NULL) {
				break;
			}
			memset(grown + cap, 0, (size_t)(next_cap - cap) * sizeof(darwin_ifstat_t));
			arr = grown;
			cap = next_cap;
		}

		darwin_ifstat_t *st = &arr[cnt];
		memcpy(st->name, tmp.name, name_len + 1);
		st->ibytes = (uint64_t)ifm2->ifm_data.ifi_ibytes;
		st->ipackets = (uint64_t)ifm2->ifm_data.ifi_ipackets;
		st->ierrors = (uint64_t)ifm2->ifm_data.ifi_ierrors;
		st->obytes = (uint64_t)ifm2->ifm_data.ifi_obytes;
		st->opackets = (uint64_t)ifm2->ifm_data.ifi_opackets;
		st->oerrors = (uint64_t)ifm2->ifm_data.ifi_oerrors;
		cnt++;
	}

	free(rtbuf);

	if (cnt == 0) {
		free(arr);
		return 0;
	}
	*out_arr = arr;
	*out_count = cnt;
	return 0;
}

static int cfdict_get_u64(CFDictionaryRef dict, CFStringRef key, uint64_t *out) {
	if (dict == NULL || key == NULL) {
		return 0;
	}
	const void *val = NULL;
	if (!CFDictionaryGetValueIfPresent(dict, (const void *)key, &val) || val == NULL) {
		return 0;
	}
	if (CFGetTypeID(val) != CFNumberGetTypeID()) {
		return 0;
	}
	int64_t s64 = 0;
	if (!CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, &s64)) {
		double dv = 0;
		if (!CFNumberGetValue((CFNumberRef)val, kCFNumberDoubleType, &dv) || dv < 0) {
			return 0;
		}
		*out = (uint64_t)dv;
		return 1;
	}
	if (s64 < 0) {
		*out = 0;
	} else {
		*out = (uint64_t)s64;
	}
	return 1;
}

static int cfdict_get_f64(CFDictionaryRef dict, CFStringRef key, double *out) {
	if (dict == NULL || key == NULL) {
		return 0;
	}
	const void *val = NULL;
	if (!CFDictionaryGetValueIfPresent(dict, (const void *)key, &val) || val == NULL) {
		return 0;
	}
	if (CFGetTypeID(val) != CFNumberGetTypeID()) {
		return 0;
	}
	double dv = 0;
	if (CFNumberGetValue((CFNumberRef)val, kCFNumberDoubleType, &dv) && isfinite(dv)) {
		*out = dv;
		return 1;
	}
	int64_t s64 = 0;
	if (CFNumberGetValue((CFNumberRef)val, kCFNumberSInt64Type, &s64)) {
		*out = (double)s64;
		return 1;
	}
	return 0;
}

static int cfstr_to_cstr(CFTypeRef ref, char *buf, size_t bufsz) {
	if (ref == NULL || bufsz == 0 || CFGetTypeID(ref) != CFStringGetTypeID()) {
		return 0;
	}
	buf[0] = '\0';
	if (CFStringGetCString((CFStringRef)ref, buf, (CFIndex)bufsz, kCFStringEncodingUTF8)) {
		return buf[0] != '\0';
	}
	return 0;
}

static int is_whole_disk_cstr(const char *s) {
	if (s == NULL || strncmp(s, "disk", 4) != 0 || s[4] == '\0') {
		return 0;
	}
	for (const char *p = s + 4; *p != '\0'; p++) {
		if (*p < '0' || *p > '9') {
			return 0;
		}
	}
	return 1;
}

typedef struct {
	char     whole_bsd[32];
	char     fallback_bsd[32];
	uint64_t bytes_read;
	uint64_t bytes_write;
	uint64_t ops_read;
	uint64_t ops_write;
	uint64_t time_read_ns;
	uint64_t time_write_ns;
} darwin_disk_entry_t;

static void record_bsd_candidate(const char *cand, darwin_disk_entry_t *dst) {
	if (cand == NULL || cand[0] == '\0') {
		return;
	}
	for (const char *p = cand; *p != '\0'; p++) {
		if (*p == ' ' || *p == '\t' || *p == '/' || *p == '"') {
			return;
		}
	}
	if (is_whole_disk_cstr(cand)) {
		if (dst->whole_bsd[0] == '\0') {
			strncpy(dst->whole_bsd, cand, sizeof(dst->whole_bsd) - 1);
			dst->whole_bsd[sizeof(dst->whole_bsd) - 1] = '\0';
		}
	} else if (dst->fallback_bsd[0] == '\0') {
		strncpy(dst->fallback_bsd, cand, sizeof(dst->fallback_bsd) - 1);
		dst->fallback_bsd[sizeof(dst->fallback_bsd) - 1] = '\0';
	}
}

static int darwin_collect_diskstats(darwin_disk_entry_t **out_arr, int *out_count) {
	*out_arr = NULL;
	*out_count = 0;

	CFMutableDictionaryRef match = IOServiceMatching("IOBlockStorageDriver");
	if (match == NULL) {
		return -1;
	}
	io_iterator_t iter = 0;
	// IOServiceGetMatchingServices consumes one reference to match.
	kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter);
	if (kr != KERN_SUCCESS || iter == 0) {
		return -1;
	}

	int cap = 16;
	int cnt = 0;
	darwin_disk_entry_t *arr = (darwin_disk_entry_t *)calloc((size_t)cap, sizeof(darwin_disk_entry_t));
	if (arr == NULL) {
		IOObjectRelease(iter);
		return -1;
	}

	io_registry_entry_t drv = 0;
	while ((drv = IOIteratorNext(iter)) != 0) {
		CFTypeRef statsRef = IORegistryEntryCreateCFProperty(drv, CFSTR("Statistics"), kCFAllocatorDefault, 0);
		if (statsRef == NULL || CFGetTypeID(statsRef) != CFDictionaryGetTypeID()) {
			if (statsRef != NULL) {
				CFRelease(statsRef);
			}
			IOObjectRelease(drv);
			continue;
		}

		if (cnt >= cap) {
			int next_cap = cap * 2;
			darwin_disk_entry_t *grown = (darwin_disk_entry_t *)realloc(arr, (size_t)next_cap * sizeof(darwin_disk_entry_t));
			if (grown == NULL) {
				CFRelease(statsRef);
				IOObjectRelease(drv);
				break;
			}
			memset(grown + cap, 0, (size_t)(next_cap - cap) * sizeof(darwin_disk_entry_t));
			arr = grown;
			cap = next_cap;
		}

		darwin_disk_entry_t *dst = &arr[cnt];
		CFDictionaryRef stats = (CFDictionaryRef)statsRef;
		(void)cfdict_get_u64(stats, CFSTR("Bytes (Read)"), &dst->bytes_read);
		(void)cfdict_get_u64(stats, CFSTR("Bytes (Write)"), &dst->bytes_write);
		(void)cfdict_get_u64(stats, CFSTR("Operations (Read)"), &dst->ops_read);
		(void)cfdict_get_u64(stats, CFSTR("Operations (Write)"), &dst->ops_write);
		(void)cfdict_get_u64(stats, CFSTR("Total Time (Read)"), &dst->time_read_ns);
		(void)cfdict_get_u64(stats, CFSTR("Total Time (Write)"), &dst->time_write_ns);
		CFRelease(statsRef);

		// 1. Prefer direct IOMedia children of IOBlockStorageDriver (avoids nested APFS synthesized diskN).
		io_iterator_t childIter = 0;
		if (IORegistryEntryGetChildIterator(drv, kIOServicePlane, &childIter) == KERN_SUCCESS && childIter != 0) {
			io_registry_entry_t child = 0;
			while ((child = IOIteratorNext(childIter)) != 0) {
				CFTypeRef bsdRef = IORegistryEntryCreateCFProperty(child, CFSTR("BSD Name"), kCFAllocatorDefault, 0);
				if (bsdRef != NULL) {
					char bsdBuf[32];
					if (cfstr_to_cstr(bsdRef, bsdBuf, sizeof(bsdBuf))) {
						record_bsd_candidate(bsdBuf, dst);
					}
					CFRelease(bsdRef);
				}
				IOObjectRelease(child);
			}
			IOObjectRelease(childIter);
		}

		// 2. Fallback: search descendants recursively if direct child had no whole-disk BSD Name.
		if (dst->whole_bsd[0] == '\0') {
			CFTypeRef subRef = IORegistryEntrySearchCFProperty(
				drv,
				kIOServicePlane,
				CFSTR("BSD Name"),
				kCFAllocatorDefault,
				kIORegistryIterateRecursively
			);
			if (subRef != NULL) {
				char bsdBuf[32];
				if (cfstr_to_cstr(subRef, bsdBuf, sizeof(bsdBuf))) {
					record_bsd_candidate(bsdBuf, dst);
				}
				CFRelease(subRef);
			}
		}

		// 3. Fallback: check parent entries in kIOServicePlane if still unresolved.
		if (dst->whole_bsd[0] == '\0' && dst->fallback_bsd[0] == '\0') {
			io_registry_entry_t parent = 0;
			if (IORegistryEntryGetParentEntry(drv, kIOServicePlane, &parent) == KERN_SUCCESS && parent != 0) {
				CFTypeRef pRef = IORegistryEntryCreateCFProperty(parent, CFSTR("BSD Name"), kCFAllocatorDefault, 0);
				if (pRef != NULL) {
					char bsdBuf[32];
					if (cfstr_to_cstr(pRef, bsdBuf, sizeof(bsdBuf))) {
						record_bsd_candidate(bsdBuf, dst);
					}
					CFRelease(pRef);
				}
				IOObjectRelease(parent);
			}
		}

		cnt++;
		IOObjectRelease(drv);
	}
	IOObjectRelease(iter);

	if (cnt == 0) {
		free(arr);
		return 0;
	}
	*out_arr = arr;
	*out_count = cnt;
	return 0;
}

// Private IOHID thermal sensor bindings resolved lazily via dlopen + dlsym.
typedef CFTypeRef (*hid_create_fn)(CFAllocatorRef);
typedef void (*hid_set_matching_fn)(CFTypeRef, CFDictionaryRef);
typedef CFArrayRef (*hid_copy_services_fn)(CFTypeRef);
typedef CFTypeRef (*hid_copy_property_fn)(CFTypeRef, CFStringRef);
typedef CFTypeRef (*hid_copy_event_fn)(CFTypeRef, int64_t, int32_t, int64_t);
typedef double (*hid_get_float_fn)(CFTypeRef, int32_t);

static pthread_mutex_t g_hid_mu = PTHREAD_MUTEX_INITIALIZER;
static CFTypeRef g_hid_client = NULL;
static int g_hid_init_attempted = 0;
static int g_hid_ready = 0;
static hid_create_fn g_hid_create = NULL;
static hid_set_matching_fn g_hid_set_matching = NULL;
static hid_copy_services_fn g_hid_copy_services = NULL;
static hid_copy_property_fn g_hid_copy_property = NULL;
static hid_copy_event_fn g_hid_copy_event = NULL;
static hid_get_float_fn g_hid_get_float = NULL;

// Must be called with g_hid_mu held.
static int darwin_ensure_hid_loaded(void) {
	if (g_hid_init_attempted) {
		return g_hid_ready;
	}
	g_hid_init_attempted = 1;

	void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
	if (h == NULL) {
		return 0;
	}
	g_hid_create = (hid_create_fn)dlsym(h, "IOHIDEventSystemClientCreate");
	if (g_hid_create == NULL) {
		g_hid_create = (hid_create_fn)dlsym(h, "IOHIDEventSystemClientCreateSimpleClient");
	}
	g_hid_set_matching = (hid_set_matching_fn)dlsym(h, "IOHIDEventSystemClientSetMatching");
	g_hid_copy_services = (hid_copy_services_fn)dlsym(h, "IOHIDEventSystemClientCopyServices");
	g_hid_copy_property = (hid_copy_property_fn)dlsym(h, "IOHIDServiceClientCopyProperty");
	g_hid_copy_event = (hid_copy_event_fn)dlsym(h, "IOHIDServiceClientCopyEvent");
	g_hid_get_float = (hid_get_float_fn)dlsym(h, "IOHIDEventGetFloatValue");

	if (g_hid_create != NULL &&
	    g_hid_set_matching != NULL &&
	    g_hid_copy_services != NULL &&
	    g_hid_copy_property != NULL &&
	    g_hid_copy_event != NULL &&
	    g_hid_get_float != NULL) {
		g_hid_ready = 1;
	}
	return g_hid_ready;
}

// Must be called with g_hid_mu held.
static CFTypeRef darwin_ensure_hid_client(void) {
	if (g_hid_client != NULL) {
		return g_hid_client;
	}

	CFTypeRef client = g_hid_create(kCFAllocatorDefault);
	if (client == NULL) {
		return NULL;
	}

	int32_t pageVal = 0xff00;
	int32_t usageVal = 5;
	CFNumberRef pageNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pageVal);
	CFNumberRef usageNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &usageVal);
	if (pageNum == NULL || usageNum == NULL) {
		if (pageNum != NULL) CFRelease(pageNum);
		if (usageNum != NULL) CFRelease(usageNum);
		CFRelease(client);
		return NULL;
	}

	const void *keys[2] = { (const void *)CFSTR("PrimaryUsagePage"), (const void *)CFSTR("PrimaryUsage") };
	const void *vals[2] = { (const void *)pageNum, (const void *)usageNum };
	CFDictionaryRef matchDict = CFDictionaryCreate(
		kCFAllocatorDefault,
		keys,
		vals,
		2,
		&kCFTypeDictionaryKeyCallBacks,
		&kCFTypeDictionaryValueCallBacks
	);
	CFRelease(pageNum);
	CFRelease(usageNum);
	if (matchDict == NULL) {
		CFRelease(client);
		return NULL;
	}

	g_hid_set_matching(client, matchDict);
	CFRelease(matchDict);

	g_hid_client = client;
	return g_hid_client;
}

typedef struct {
	char   product[96];
	double celsius;
} darwin_hid_temp_t;

static int darwin_collect_hid_temperatures(darwin_hid_temp_t **out_arr, int *out_count) {
	*out_arr = NULL;
	*out_count = 0;

	pthread_mutex_lock(&g_hid_mu);

	if (!darwin_ensure_hid_loaded()) {
		pthread_mutex_unlock(&g_hid_mu);
		return -1;
	}

	CFTypeRef client = darwin_ensure_hid_client();
	if (client == NULL) {
		pthread_mutex_unlock(&g_hid_mu);
		return -1;
	}

	CFArrayRef services = g_hid_copy_services(client);
	if (services == NULL) {
		CFRelease(g_hid_client);
		g_hid_client = NULL;
		pthread_mutex_unlock(&g_hid_mu);
		return 0;
	}

	CFIndex total = CFArrayGetCount(services);
	if (total <= 0) {
		CFRelease(services);
		pthread_mutex_unlock(&g_hid_mu);
		return 0;
	}

	darwin_hid_temp_t *arr = (darwin_hid_temp_t *)calloc((size_t)total, sizeof(darwin_hid_temp_t));
	if (arr == NULL) {
		CFRelease(services);
		pthread_mutex_unlock(&g_hid_mu);
		return -1;
	}

	const int64_t kIOHIDEventTypeTemperature = 15;
	const int32_t kIOHIDEventFieldTemperatureLevel = (15 << 16);
	int valid = 0;

	for (CFIndex i = 0; i < total; i++) {
		CFTypeRef svc = CFArrayGetValueAtIndex(services, i);
		if (svc == NULL) {
			continue;
		}
		CFTypeRef event = g_hid_copy_event(svc, kIOHIDEventTypeTemperature, 0, 0);
		if (event == NULL) {
			continue;
		}
		double tempC = g_hid_get_float(event, kIOHIDEventFieldTemperatureLevel);
		CFRelease(event);
		if (!isfinite(tempC) || tempC < 10.0 || tempC > 130.0) {
			continue;
		}

		char prodBuf[96];
		prodBuf[0] = '\0';
		CFTypeRef prodRef = g_hid_copy_property(svc, CFSTR("Product"));
		if (prodRef != NULL) {
			(void)cfstr_to_cstr(prodRef, prodBuf, sizeof(prodBuf));
			CFRelease(prodRef);
		}
		if (prodBuf[0] == '\0') {
			snprintf(prodBuf, sizeof(prodBuf), "sensor-%ld", (long)i);
		}

		strncpy(arr[valid].product, prodBuf, sizeof(arr[valid].product) - 1);
		arr[valid].product[sizeof(arr[valid].product) - 1] = '\0';
		arr[valid].celsius = tempC;
		valid++;
	}

	CFRelease(services);
	pthread_mutex_unlock(&g_hid_mu);

	if (valid == 0) {
		free(arr);
		return 0;
	}
	*out_arr = arr;
	*out_count = valid;
	return 0;
}

static int darwin_read_gpu_stats(double *out_pct, uint64_t *out_mem_bytes) {
	*out_pct = 0;
	*out_mem_bytes = 0;

	CFMutableDictionaryRef match = IOServiceMatching("IOAccelerator");
	if (match == NULL) {
		return -1;
	}
	io_iterator_t iter = 0;
	kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter);
	if (kr != KERN_SUCCESS || iter == 0) {
		return -1;
	}

	int found = 0;
	double best_pct = 0;
	uint64_t best_mem = 0;

	io_registry_entry_t entry = 0;
	while ((entry = IOIteratorNext(iter)) != 0) {
		CFTypeRef perfRef = IORegistryEntryCreateCFProperty(entry, CFSTR("PerformanceStatistics"), kCFAllocatorDefault, 0);
		if (perfRef != NULL && CFGetTypeID(perfRef) == CFDictionaryGetTypeID()) {
			CFDictionaryRef perf = (CFDictionaryRef)perfRef;
			double pct = 0;
			int has_pct = cfdict_get_f64(perf, CFSTR("Device Utilization %"), &pct);
			if (!has_pct) {
				has_pct = cfdict_get_f64(perf, CFSTR("Renderer Utilization %"), &pct);
			}
			if (!has_pct) {
				has_pct = cfdict_get_f64(perf, CFSTR("GPU Activity (%)"), &pct);
			}

			uint64_t mem = 0;
			if (!cfdict_get_u64(perf, CFSTR("In use system memory"), &mem)) {
				if (!cfdict_get_u64(perf, CFSTR("In use system memory (driver)"), &mem)) {
					if (!cfdict_get_u64(perf, CFSTR("Alloc system memory"), &mem)) {
						(void)cfdict_get_u64(perf, CFSTR("vramUsedBytes"), &mem);
					}
				}
			}

			if (has_pct) {
				if (!found || pct > best_pct) {
					best_pct = pct;
				}
				found = 1;
			}
			if (mem > best_mem) {
				best_mem = mem;
			}
		}
		if (perfRef != NULL) {
			CFRelease(perfRef);
		}
		IOObjectRelease(entry);
	}
	IOObjectRelease(iter);

	if (!found) {
		return -1;
	}
	*out_pct = best_pct;
	*out_mem_bytes = best_mem;
	return 0;
}
*/
import "C"

import (
	"fmt"
	"math"
	"strings"
	"sync"
	"unsafe"
)

var (
	darwinHWCachedOnce sync.Once
	darwinCachedMemB   uint64
	darwinCachedPageB  uint64
)

func getDarwinStaticMemoryHW(defaultPage uint64) (totalBytes uint64, pageBytes uint64) {
	darwinHWCachedOnce.Do(func() {
		cMemName := C.CString("hw.memsize")
		defer C.free(unsafe.Pointer(cMemName))
		var mem C.uint64_t
		if C.darwin_sysctl_u64(cMemName, &mem) == 0 && mem > 0 {
			darwinCachedMemB = uint64(mem)
		}

		cPageName := C.CString("hw.pagesize")
		defer C.free(unsafe.Pointer(cPageName))
		var pg C.uint64_t
		if C.darwin_sysctl_u64(cPageName, &pg) == 0 && pg > 0 {
			darwinCachedPageB = uint64(pg)
		}
	})
	pageBytes = darwinCachedPageB
	if pageBytes == 0 {
		pageBytes = defaultPage
	}
	if pageBytes == 0 {
		pageBytes = 4096
	}
	return darwinCachedMemB, pageBytes
}

func readDarwinMachCPUTicks() ([]string, []uint64, bool) {
	var cpuCount C.natural_t
	var cpuInfo C.processor_info_array_t
	var infoCount C.mach_msg_type_number_t

	host := C.mach_host_self()
	kr := C.host_processor_info(host, C.PROCESSOR_CPU_LOAD_INFO, &cpuCount, &cpuInfo, &infoCount)
	C.mach_port_deallocate(C.mach_task_self_, host)
	if kr != C.KERN_SUCCESS {
		return nil, nil, false
	}
	if cpuInfo != nil && infoCount > 0 {
		defer C.vm_deallocate(
			C.mach_task_self_,
			C.vm_address_t(uintptr(unsafe.Pointer(cpuInfo))),
			C.vm_size_t(infoCount)*C.vm_size_t(C.sizeof_integer_t),
		)
	}

	cores := int(cpuCount)
	stride := int(C.CPU_STATE_MAX)
	if cores <= 0 || stride < 4 || cpuInfo == nil || int(infoCount) < cores*stride {
		return nil, nil, false
	}

	raw := unsafe.Slice((*C.integer_t)(unsafe.Pointer(cpuInfo)), int(infoCount))
	var sumUser, sumNice, sumSys, sumIdle uint64
	coreLines := make([]string, 0, cores)

	for i := 0; i < cores; i++ {
		base := i * stride
		u := uint64(uint32(raw[base+int(C.CPU_STATE_USER)]))
		n := uint64(uint32(raw[base+int(C.CPU_STATE_NICE)]))
		s := uint64(uint32(raw[base+int(C.CPU_STATE_SYSTEM)]))
		id := uint64(uint32(raw[base+int(C.CPU_STATE_IDLE)]))

		sumUser += u
		sumNice += n
		sumSys += s
		sumIdle += id

		coreLines = append(coreLines, fmt.Sprintf("cpu%d %d %d %d %d 0 0 0 0", i, u, n, s, id))
	}

	cpuLines := make([]string, 0, cores+1)
	cpuLines = append(cpuLines, fmt.Sprintf("cpu  %d %d %d %d 0 0 0 0", sumUser, sumNice, sumSys, sumIdle))
	cpuLines = append(cpuLines, coreLines...)

	return cpuLines, []uint64{sumUser, sumNice, sumSys, sumIdle}, true
}

func readDarwinLoadAvg() (string, bool) {
	var avg [3]C.double
	if C.getloadavg(&avg[0], 3) < 3 {
		return "", false
	}
	l0, l1, l2 := float64(avg[0]), float64(avg[1]), float64(avg[2])
	if math.IsNaN(l0) || math.IsNaN(l1) || math.IsNaN(l2) ||
		math.IsInf(l0, 0) || math.IsInf(l1, 0) || math.IsInf(l2, 0) ||
		l0 < 0 || l1 < 0 || l2 < 0 {
		return "", false
	}
	return fmt.Sprintf("%.2f %.2f %.2f", l0, l1, l2), true
}

func readDarwinMemoryAndPressure(defaultPage uint64) ([]string, int, bool) {
	totalBytes, pageBytes := getDarwinStaticMemoryHW(defaultPage)
	if totalBytes == 0 {
		return nil, 0, false
	}

	var freeP, inactiveP, specP, extP C.uint64_t
	if C.darwin_read_vm_stat64(&freeP, &inactiveP, &specP, &extP) != 0 {
		return nil, 0, false
	}

	availBytes := (uint64(freeP) + uint64(inactiveP) + uint64(specP)) * pageBytes
	if availBytes > totalBytes {
		availBytes = totalBytes
	}
	cachedBytes := uint64(extP) * pageBytes

	var swapTotalKB, swapFreeKB C.uint64_t
	_ = C.darwin_read_swap_kb(&swapTotalKB, &swapFreeKB)

	pressure := 0
	cPressName := C.CString("kern.memorystatus_vm_pressure_level")
	defer C.free(unsafe.Pointer(cPressName))
	var rawPress C.int32_t
	if C.darwin_sysctl_i32(cPressName, &rawPress) == 0 && rawPress > 0 {
		pressure = int(rawPress)
	}

	lines := []string{
		fmt.Sprintf("MemTotal: %d kB", totalBytes/1024),
		fmt.Sprintf("MemAvailable: %d kB", availBytes/1024),
		fmt.Sprintf("Cached: %d kB", cachedBytes/1024),
		fmt.Sprintf("SwapTotal: %d kB", uint64(swapTotalKB)),
		fmt.Sprintf("SwapFree: %d kB", uint64(swapFreeKB)),
	}
	return lines, pressure, true
}

func readDarwinNetworkLines() ([]string, bool) {
	var arrPtr *C.darwin_ifstat_t
	var count C.int
	if C.darwin_collect_ifstats(&arrPtr, &count) != 0 {
		return nil, false
	}
	if arrPtr != nil {
		defer C.free(unsafe.Pointer(arrPtr))
	}
	n := int(count)
	if n <= 0 || arrPtr == nil {
		return nil, false
	}

	entries := unsafe.Slice(arrPtr, n)
	seen := make(map[string]bool, n)
	result := make([]string, 0, n)
	for _, e := range entries {
		name := strings.TrimSuffix(sanitizeInterfaceToken(C.GoString(&e.name[0])), "*")
		if name == "" || strings.HasPrefix(name, "lo") || seen[name] {
			continue
		}
		seen[name] = true
		result = append(result, fmt.Sprintf(
			"%s: %d %d %d 0 0 0 0 0 %d %d %d 0 0 0 0 0",
			name,
			uint64(e.ibytes),
			uint64(e.ipackets),
			uint64(e.ierrors),
			uint64(e.obytes),
			uint64(e.opackets),
			uint64(e.oerrors),
		))
	}
	if len(result) == 0 {
		return nil, false
	}
	return result, true
}

func readDarwinDiskstatsLines() ([]string, bool) {
	var arrPtr *C.darwin_disk_entry_t
	var count C.int
	if C.darwin_collect_diskstats(&arrPtr, &count) != 0 {
		return nil, false
	}
	if arrPtr != nil {
		defer C.free(unsafe.Pointer(arrPtr))
	}
	n := int(count)
	if n <= 0 || arrPtr == nil {
		return nil, false
	}

	entries := unsafe.Slice(arrPtr, n)
	drivers := make([]darwinDriverStats, 0, n)
	for _, e := range entries {
		drivers = append(drivers, darwinDriverStats{
			wholeBSDName:    sanitizeSingleLine(C.GoString(&e.whole_bsd[0])),
			fallbackBSDName: sanitizeSingleLine(C.GoString(&e.fallback_bsd[0])),
			hasStats:        true,
			bytesRead:       uint64(e.bytes_read),
			bytesWrite:      uint64(e.bytes_write),
			opsRead:         uint64(e.ops_read),
			opsWrite:        uint64(e.ops_write),
			timeReadNs:      uint64(e.time_read_ns),
			timeWriteNs:     uint64(e.time_write_ns),
		})
	}

	lines := formatDarwinDriverStats(drivers)
	if len(lines) == 0 {
		return nil, false
	}
	return lines, true
}

func readDarwinTemperatures() ([]SM2RawTemperature, bool) {
	var arrPtr *C.darwin_hid_temp_t
	var count C.int
	if C.darwin_collect_hid_temperatures(&arrPtr, &count) != 0 {
		return nil, false
	}
	if arrPtr != nil {
		defer C.free(unsafe.Pointer(arrPtr))
	}
	n := int(count)
	if n <= 0 || arrPtr == nil {
		return nil, false
	}

	entries := unsafe.Slice(arrPtr, n)
	raw := make([]darwinRawTempSensor, 0, n)
	for _, e := range entries {
		raw = append(raw, darwinRawTempSensor{
			Product: sanitizeSingleLine(C.GoString(&e.product[0])),
			Celsius: float64(e.celsius),
		})
	}

	curated := curateDarwinTemperatures(raw)
	if len(curated) == 0 {
		return nil, false
	}
	return curated, true
}

func readDarwinGPUStats() (gpuPercent float64, gpuMemBytes uint64, ok bool) {
	var pct C.double
	var mem C.uint64_t
	if C.darwin_read_gpu_stats(&pct, &mem) != 0 {
		return 0, 0, false
	}
	val := float64(pct)
	if math.IsNaN(val) || math.IsInf(val, 0) {
		return 0, 0, false
	}
	return clampPercent(val), uint64(mem), true
}
