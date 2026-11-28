#include "CDriveKit.h"

#include <stdio.h>
#include <string.h>

#if defined(__APPLE__)

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/storage/ata/ATASMARTLib.h>

// Apple's NVMe SMART user client is not part of the public SDK. The UUIDs and
// the interface layout below match the definitions used by smartmontools
// (os_darwin / NVMeSMARTLibExternal.h), which talk to the same IONVMeFamily
// user client shipped with macOS.
#define DT_NVME_SMART_CAPABLE_KEY "NVMe SMART Capable"
#define DT_ATA_SMART_CAPABLE_KEY "SMART Capable"

#define DT_kIONVMeSMARTUserClientTypeID                                                              \
    CFUUIDGetConstantUUIDWithBytes(NULL, 0xAA, 0x0F, 0xA6, 0xF9, 0xC2, 0xD6, 0x45, 0x7F, 0xB1, 0x0B, \
                                   0x59, 0xA1, 0x32, 0x53, 0x29, 0x2F)
#define DT_kIONVMeSMARTInterfaceID                                                                   \
    CFUUIDGetConstantUUIDWithBytes(NULL, 0xcc, 0xd1, 0xdb, 0x19, 0xfd, 0x9a, 0x4d, 0xaf, 0xbf, 0x95, \
                                   0x12, 0x45, 0x4b, 0x23, 0x0a, 0xb6)

typedef struct DTNVMeSMARTInterface {
    IUNKNOWN_C_GUTS;
    UInt16 version;
    UInt16 revision;
    IOReturn (*SMARTReadData)(void *interface, void *nvme_smart_log);
    IOReturn (*GetIdentifyData)(void *interface, void *nvme_id_ctrl, unsigned int ns);
    IOReturn (*GetFieldCounters)(void *interface, char *field_counters);
    IOReturn (*ScheduleBGRefresh)(void *interface);
    IOReturn (*GetLogPage)(void *interface, void *data, unsigned int log_page_id, unsigned int num_dwords);
    IOReturn (*GetSystemCounters)(void *interface, char *counters, unsigned int *size);
    IOReturn (*GetAlgorithmCounters)(void *interface, char *counters, unsigned int *size);
} DTNVMeSMARTInterface;

static void dt_err(char *err, size_t len, const char *fmt, unsigned int code) {
    if (err && len) snprintf(err, len, fmt, code);
}

static int dt_bool_property(io_registry_entry_t entry, const char *key) {
    CFStringRef cfkey = CFStringCreateWithCString(kCFAllocatorDefault, key, kCFStringEncodingUTF8);
    if (!cfkey) return 0;
    CFTypeRef v = IORegistryEntryCreateCFProperty(entry, cfkey, kCFAllocatorDefault, 0);
    CFRelease(cfkey);
    int result = 0;
    if (v) {
        if (CFGetTypeID(v) == CFBooleanGetTypeID()) result = CFBooleanGetValue((CFBooleanRef)v) ? 1 : 0;
        CFRelease(v);
    }
    return result;
}

/// Walks from the IOMedia for `bsd` up the service plane until an entry
/// advertising `key` = true is found. Caller releases the returned object.
static io_service_t dt_find_capable_service(const char *bsd, const char *key) {
    CFMutableDictionaryRef match = IOBSDNameMatching(MACH_PORT_NULL, 0, bsd);
    if (!match) return IO_OBJECT_NULL;
    io_service_t entry = IOServiceGetMatchingService(MACH_PORT_NULL, match);
    for (int depth = 0; entry != IO_OBJECT_NULL && depth < 24; depth++) {
        if (dt_bool_property(entry, key)) return entry;
        io_registry_entry_t parent = IO_OBJECT_NULL;
        kern_return_t kr = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent);
        IOObjectRelease(entry);
        entry = (kr == KERN_SUCCESS) ? parent : IO_OBJECT_NULL;
    }
    if (entry != IO_OBJECT_NULL) IOObjectRelease(entry);
    return IO_OBJECT_NULL;
}

int dt_smart_capability(const char *bsd_name, int *kind) {
    io_service_t s = dt_find_capable_service(bsd_name, DT_NVME_SMART_CAPABLE_KEY);
    if (s) {
        IOObjectRelease(s);
        if (kind) *kind = 2;
        return 1;
    }
    s = dt_find_capable_service(bsd_name, DT_ATA_SMART_CAPABLE_KEY);
    if (s) {
        IOObjectRelease(s);
        if (kind) *kind = 1;
        return 1;
    }
    if (kind) *kind = 0;
    return 0;
}

static int dt_nvme_open(const char *bsd, IOCFPlugInInterface ***plugin_out, DTNVMeSMARTInterface ***iface_out,
                        char *err, size_t err_len) {
    io_service_t service = dt_find_capable_service(bsd, DT_NVME_SMART_CAPABLE_KEY);
    if (!service) {
        dt_err(err, err_len, "device does not advertise NVMe SMART capability (%u)", 0);
        return -1;
    }
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(service, DT_kIONVMeSMARTUserClientTypeID,
                                                         kIOCFPlugInInterfaceID, &plugin, &score);
    IOObjectRelease(service);
    if (kr != KERN_SUCCESS || !plugin) {
        dt_err(err, err_len, "IOCreatePlugInInterfaceForService (NVMe) failed: 0x%x", (unsigned)kr);
        return -2;
    }
    DTNVMeSMARTInterface **iface = NULL;
    HRESULT hr = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(DT_kIONVMeSMARTInterfaceID), (LPVOID *)&iface);
    if (hr != S_OK || !iface) {
        IODestroyPlugInInterface(plugin);
        dt_err(err, err_len, "QueryInterface (NVMe SMART) failed: 0x%x", (unsigned)hr);
        return -3;
    }
    *plugin_out = plugin;
    *iface_out = iface;
    return 0;
}

int dt_nvme_smart_read(const char *bsd_name, uint8_t out_log[512], char *err, size_t err_len) {
    IOCFPlugInInterface **plugin = NULL;
    DTNVMeSMARTInterface **iface = NULL;
    int rc = dt_nvme_open(bsd_name, &plugin, &iface, err, err_len);
    if (rc != 0) return rc;
    memset(out_log, 0, 512);
    IOReturn r = (*iface)->SMARTReadData(iface, out_log);
    (*iface)->Release(iface);
    IODestroyPlugInInterface(plugin);
    if (r != kIOReturnSuccess) {
        dt_err(err, err_len, "NVMe SMARTReadData failed: 0x%x", (unsigned)r);
        return -4;
    }
    return 0;
}

int dt_nvme_identify(const char *bsd_name, uint8_t out_identify[4096], char *err, size_t err_len) {
    IOCFPlugInInterface **plugin = NULL;
    DTNVMeSMARTInterface **iface = NULL;
    int rc = dt_nvme_open(bsd_name, &plugin, &iface, err, err_len);
    if (rc != 0) return rc;
    memset(out_identify, 0, 4096);
    IOReturn r = (*iface)->GetIdentifyData(iface, out_identify, 0);
    (*iface)->Release(iface);
    IODestroyPlugInInterface(plugin);
    if (r != kIOReturnSuccess) {
        dt_err(err, err_len, "NVMe GetIdentifyData failed: 0x%x", (unsigned)r);
        return -4;
    }
    return 0;
}

int dt_ata_smart_read(const char *bsd_name, uint8_t out_data[512], uint8_t out_thresholds[512],
                      int *threshold_exceeded, char *err, size_t err_len) {
    io_service_t service = dt_find_capable_service(bsd_name, DT_ATA_SMART_CAPABLE_KEY);
    if (!service) {
        dt_err(err, err_len, "device does not advertise ATA SMART capability (%u)", 0);
        return -1;
    }
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(service, kIOATASMARTUserClientTypeID,
                                                         kIOCFPlugInInterfaceID, &plugin, &score);
    IOObjectRelease(service);
    if (kr != KERN_SUCCESS || !plugin) {
        dt_err(err, err_len, "IOCreatePlugInInterfaceForService (ATA) failed: 0x%x", (unsigned)kr);
        return -2;
    }
    IOATASMARTInterface **smart = NULL;
    HRESULT hr = (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOATASMARTInterfaceID), (LPVOID *)&smart);
    if (hr != S_OK || !smart) {
        IODestroyPlugInInterface(plugin);
        dt_err(err, err_len, "QueryInterface (ATA SMART) failed: 0x%x", (unsigned)hr);
        return -3;
    }
    int rc = 0;
    (*smart)->SMARTEnableDisableOperations(smart, true);
    Boolean exceeded = false;
    IOReturn r = (*smart)->SMARTReturnStatus(smart, &exceeded);
    if (threshold_exceeded) *threshold_exceeded = (r == kIOReturnSuccess && exceeded) ? 1 : 0;

    ATASMARTData data;
    memset(&data, 0, sizeof(data));
    r = (*smart)->SMARTReadData(smart, &data);
    if (r != kIOReturnSuccess) {
        dt_err(err, err_len, "ATA SMARTReadData failed: 0x%x", (unsigned)r);
        rc = -4;
    } else {
        memcpy(out_data, &data, sizeof(data) < 512 ? sizeof(data) : 512);
        ATASMARTDataThresholds th;
        memset(&th, 0, sizeof(th));
        if ((*smart)->SMARTReadDataThresholds(smart, &th) == kIOReturnSuccess)
            memcpy(out_thresholds, &th, sizeof(th) < 512 ? sizeof(th) : 512);
        else
            memset(out_thresholds, 0, 512);
    }
    (*smart)->Release(smart);
    IODestroyPlugInInterface(plugin);
    return rc;
}

#else  /* !__APPLE__ */

static int dt_unsupported(char *err, size_t err_len) {
    if (err && err_len) snprintf(err, err_len, "IOKit SMART access is only available on macOS");
    return -100;
}

int dt_smart_capability(const char *bsd_name, int *kind) {
    (void)bsd_name;
    if (kind) *kind = 0;
    return 0;
}

int dt_nvme_smart_read(const char *bsd_name, uint8_t out_log[512], char *err, size_t err_len) {
    (void)bsd_name; (void)out_log;
    return dt_unsupported(err, err_len);
}

int dt_nvme_identify(const char *bsd_name, uint8_t out_identify[4096], char *err, size_t err_len) {
    (void)bsd_name; (void)out_identify;
    return dt_unsupported(err, err_len);
}

int dt_ata_smart_read(const char *bsd_name, uint8_t out_data[512], uint8_t out_thresholds[512],
                      int *threshold_exceeded, char *err, size_t err_len) {
    (void)bsd_name; (void)out_data; (void)out_thresholds; (void)threshold_exceeded;
    return dt_unsupported(err, err_len);
}

#endif
