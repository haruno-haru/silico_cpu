#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <erl_nif.h>

#if defined(__APPLE__)
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <AvailabilityMacros.h>
#include <sys/sysctl.h>
#include <sys/types.h>
#endif

#if defined(__linux__)
#include <fcntl.h>
#include <sched.h>
#if defined(__ANDROID__)
#include <sys/system_properties.h>
#else
#include <spawn.h>
#include <sys/wait.h>
#endif
#if defined(__aarch64__) || defined(__riscv)
#include <sys/auxv.h>
#endif
#if defined(__aarch64__)
#include <sys/prctl.h>
#endif
#include <sys/syscall.h>
#if defined(__GLIBC__) && !defined(__UCLIBC__)
#include <gnu/libc-version.h>
#endif
#ifndef O_CLOEXEC
#define O_CLOEXEC 0
#endif
#endif

#if defined(__x86_64__) || defined(_M_X64)
#include <cpuid.h>
#endif

/* ---------------- Term Helpers ---------------- */

static ERL_NIF_TERM make_bin_len(ErlNifEnv *env, const char *s, size_t len) {
    ERL_NIF_TERM term;
    unsigned char *dst = enif_make_new_binary(env, len, &term);
    if (dst && len > 0) {
        memcpy(dst, s, len);
    }
    return term;
}

static ERL_NIF_TERM make_bin(ErlNifEnv *env, const char *s) {
    return make_bin_len(env, s, strlen(s));
}

static void map_put(ErlNifEnv *env, ERL_NIF_TERM *map, const char *key, ERL_NIF_TERM val) {
    ERL_NIF_TERM k = enif_make_atom(env, key);
    ERL_NIF_TERM next;
    if (enif_make_map_put(env, *map, k, val, &next)) {
        *map = next;
    }
}

static ERL_NIF_TERM make_host_endian(ErlNifEnv *env) {
    const uint16_t probe = 0x0102u;
    const unsigned char *b = (const unsigned char *)&probe;
    return enif_make_atom(env, (b[0] == 0x02u) ? "little" : "big");
}

static ERL_NIF_TERM make_host_arch(ErlNifEnv *env) {
#if defined(__aarch64__) || defined(_M_ARM64)
    return enif_make_atom(env, "aarch64");
#elif defined(__x86_64__) || defined(_M_X64)
    return enif_make_atom(env, "x86_64");
#elif defined(__riscv) && (__riscv_xlen == 64)
    return enif_make_atom(env, "riscv64");
#elif defined(__riscv) && (__riscv_xlen == 32)
    return enif_make_atom(env, "riscv32");
#elif defined(__arm__)
    return enif_make_atom(env, "arm");
#elif defined(__i386__)
    return enif_make_atom(env, "x86");
#else
    return enif_make_atom(env, "unknown");
#endif
}

static ERL_NIF_TERM make_host_os(ErlNifEnv *env) {
#if defined(__APPLE__)
    return enif_make_atom(env, "macos");
#elif defined(__linux__)
    return enif_make_atom(env, "linux");
#elif defined(__FreeBSD__)
    return enif_make_atom(env, "freebsd");
#else
    return enif_make_atom(env, "unknown");
#endif
}

#if defined(__aarch64__) && (defined(__APPLE__) || defined(__linux__))
static uint64_t read_arm64_cntfrq_hz(void) {
    uint64_t freq = 0;
    __asm__ __volatile__("mrs %0, cntfrq_el0" : "=r"(freq));
    return freq;
}
#endif

/* ---------------- x86_64 CPUID + XGETBV ---------------- */

#if defined(__x86_64__) || defined(_M_X64)
static uint64_t read_xcr0(void) {
    uint32_t eax = 0, edx = 0;
    __asm__ __volatile__("xgetbv" : "=a"(eax), "=d"(edx) : "c"(0));
    return ((uint64_t)edx << 32) | (uint64_t)eax;
}

static void probe_x86_cpuid(
    ErlNifEnv *env,
    int force_os_avx512,
    ERL_NIF_TERM *out_vendor,
    ERL_NIF_TERM *out_brand,
    ERL_NIF_TERM *out_features,
    uint64_t *out_vlen_bits
) {
    unsigned int eax = 0, ebx = 0, ecx = 0, edx = 0;
    unsigned int max_leaf = __get_cpuid_max(0, NULL);
    unsigned int max_ext = __get_cpuid_max(0x80000000u, NULL);

    if (__get_cpuid(0, &eax, &ebx, &ecx, &edx)) {
        char vendor[13];
        memcpy(vendor + 0, &ebx, 4);
        memcpy(vendor + 4, &edx, 4);
        memcpy(vendor + 8, &ecx, 4);
        vendor[12] = '\0';
        *out_vendor = make_bin(env, vendor);
    }

    if (max_ext >= 0x80000004u) {
        char brand[49];
        memset(brand, 0, sizeof(brand));
        for (unsigned int i = 0; i < 3; i++) {
            __cpuid(0x80000002u + i, eax, ebx, ecx, edx);
            memcpy(brand + i * 16 + 0, &eax, 4);
            memcpy(brand + i * 16 + 4, &ebx, 4);
            memcpy(brand + i * 16 + 8, &ecx, 4);
            memcpy(brand + i * 16 + 12, &edx, 4);
        }
        char *p = brand;
        while (*p == ' ') p++;
        size_t blen = strlen(p);
        while (blen > 0 && p[blen - 1] == ' ') blen--;
        if (blen > 0) {
            *out_brand = make_bin_len(env, p, blen);
        }
    }

    ERL_NIF_TERM feats = enif_make_list(env, 0);
    uint64_t vlen = 128;

    int os_avx = 0;
    int os_avx512 = 0;
    int os_amx = 0;

    if (max_leaf >= 1) {
        __cpuid(1, eax, ebx, ecx, edx);
        if (edx & (1u << 25)) feats = enif_make_list_cell(env, make_bin(env, "sse"), feats);
        if (edx & (1u << 26)) feats = enif_make_list_cell(env, make_bin(env, "sse2"), feats);
        if (ecx & (1u << 0))  feats = enif_make_list_cell(env, make_bin(env, "sse3"), feats);
        if (ecx & (1u << 1))  feats = enif_make_list_cell(env, make_bin(env, "pclmulqdq"), feats);
        if (ecx & (1u << 9))  feats = enif_make_list_cell(env, make_bin(env, "ssse3"), feats);
        if (ecx & (1u << 13)) feats = enif_make_list_cell(env, make_bin(env, "cx16"), feats);
        if (ecx & (1u << 19)) feats = enif_make_list_cell(env, make_bin(env, "sse4_1"), feats);
        if (ecx & (1u << 20)) feats = enif_make_list_cell(env, make_bin(env, "sse4_2"), feats);
        if (ecx & (1u << 22)) feats = enif_make_list_cell(env, make_bin(env, "movbe"), feats);
        if (ecx & (1u << 23)) feats = enif_make_list_cell(env, make_bin(env, "popcnt"), feats);
        if (ecx & (1u << 25)) feats = enif_make_list_cell(env, make_bin(env, "aes"), feats);
        if (ecx & (1u << 26)) feats = enif_make_list_cell(env, make_bin(env, "xsave"), feats);
        if (ecx & (1u << 30)) feats = enif_make_list_cell(env, make_bin(env, "rdrand"), feats);

        int osxsave = (ecx & (1u << 27)) != 0;
        if (osxsave) {
            uint64_t xcr0 = read_xcr0();
            os_avx = ((xcr0 & 0x6u) == 0x6u);
            os_avx512 = (os_avx && ((xcr0 & 0xe0u) == 0xe0u)) || (force_os_avx512 != 0);
            /* Note: on Linux, XCR0[18:17] indicates OS XSTATE support for AMX;
               using AMX tiles in a process also requires arch_prctl(ARCH_REQ_XCOMP_PERM). */
            os_amx = ((xcr0 & ((1ULL << 17) | (1ULL << 18))) == ((1ULL << 17) | (1ULL << 18)));
        } else if (force_os_avx512 != 0) {
            os_avx512 = 1;
        }

        if (os_avx && (ecx & (1u << 28))) {
            feats = enif_make_list_cell(env, make_bin(env, "avx"), feats);
            if (vlen < 256) vlen = 256;
        }
        if (os_avx && (ecx & (1u << 12))) feats = enif_make_list_cell(env, make_bin(env, "fma"), feats);
        if (os_avx && (ecx & (1u << 29))) feats = enif_make_list_cell(env, make_bin(env, "f16c"), feats);
    }

    if (max_leaf >= 7) {
        __cpuid_count(7, 0, eax, ebx, ecx, edx);
        unsigned int max_sub = eax;
        if (ebx & (1u << 3))  feats = enif_make_list_cell(env, make_bin(env, "bmi1"), feats);
        if (ebx & (1u << 8))  feats = enif_make_list_cell(env, make_bin(env, "bmi2"), feats);
        if (ebx & (1u << 18)) feats = enif_make_list_cell(env, make_bin(env, "rdseed"), feats);
        if (ebx & (1u << 19)) feats = enif_make_list_cell(env, make_bin(env, "adx"), feats);
        if (ebx & (1u << 29)) feats = enif_make_list_cell(env, make_bin(env, "sha"), feats);
        if (os_avx && (ebx & (1u << 5))) {
            feats = enif_make_list_cell(env, make_bin(env, "avx2"), feats);
            if (vlen < 256) vlen = 256;
        }
        if (os_avx512 && (ebx & (1u << 16))) {
            feats = enif_make_list_cell(env, make_bin(env, "avx512f"), feats);
            if (vlen < 512) vlen = 512;
        }
        if (os_avx512 && (ebx & (1u << 17))) feats = enif_make_list_cell(env, make_bin(env, "avx512dq"), feats);
        if (os_avx512 && (ebx & (1u << 21))) feats = enif_make_list_cell(env, make_bin(env, "avx512_ifma"), feats);
        if (os_avx512 && (ebx & (1u << 28))) feats = enif_make_list_cell(env, make_bin(env, "avx512cd"), feats);
        if (os_avx512 && (ebx & (1u << 30))) feats = enif_make_list_cell(env, make_bin(env, "avx512bw"), feats);
        if (os_avx512 && (ebx & (1u << 31))) feats = enif_make_list_cell(env, make_bin(env, "avx512vl"), feats);
        if (os_avx512 && (ecx & (1u << 1)))  feats = enif_make_list_cell(env, make_bin(env, "avx512_vbmi"), feats);
        if (os_avx512 && (ecx & (1u << 6)))  feats = enif_make_list_cell(env, make_bin(env, "avx512_vbmi2"), feats);
        if (ecx & (1u << 8))                 feats = enif_make_list_cell(env, make_bin(env, "gfni"), feats);
        if (os_avx && (ecx & (1u << 9)))     feats = enif_make_list_cell(env, make_bin(env, "vaes"), feats);
        if (os_avx && (ecx & (1u << 10)))    feats = enif_make_list_cell(env, make_bin(env, "vpclmulqdq"), feats);
        if (os_avx512 && (ecx & (1u << 11))) feats = enif_make_list_cell(env, make_bin(env, "avx512_vnni"), feats);
        if (os_avx512 && (ecx & (1u << 12))) feats = enif_make_list_cell(env, make_bin(env, "avx512_bitalg"), feats);
        if (os_avx512 && (ecx & (1u << 14))) feats = enif_make_list_cell(env, make_bin(env, "avx512_vpopcntdq"), feats);
        if (os_avx512 && (edx & (1u << 23))) feats = enif_make_list_cell(env, make_bin(env, "avx512_fp16"), feats);
        if (os_amx && (edx & (1u << 24)))    feats = enif_make_list_cell(env, make_bin(env, "amx_tile"), feats);
        if (os_amx && (edx & (1u << 22)))    feats = enif_make_list_cell(env, make_bin(env, "amx_bf16"), feats);
        if (os_amx && (edx & (1u << 25)))    feats = enif_make_list_cell(env, make_bin(env, "amx_int8"), feats);

        if (max_sub >= 1) {
            __cpuid_count(7, 1, eax, ebx, ecx, edx);
            if (os_avx && (eax & (1u << 0)))     feats = enif_make_list_cell(env, make_bin(env, "sha512"), feats);
            if (os_avx && (eax & (1u << 1)))     feats = enif_make_list_cell(env, make_bin(env, "sm3"), feats);
            if (os_avx && (eax & (1u << 2)))     feats = enif_make_list_cell(env, make_bin(env, "sm4"), feats);
            if (os_avx && (eax & (1u << 4)))     feats = enif_make_list_cell(env, make_bin(env, "avx_vnni"), feats);
            if (os_avx512 && (eax & (1u << 5)))  feats = enif_make_list_cell(env, make_bin(env, "avx512_bf16"), feats);
            if (os_amx && (eax & (1u << 21)))    feats = enif_make_list_cell(env, make_bin(env, "amx_fp16"), feats);
            if (os_avx && (eax & (1u << 23)))    feats = enif_make_list_cell(env, make_bin(env, "avx_ifma"), feats);
            if (os_avx512 && (edx & (1u << 19)) && max_leaf >= 0x24u) {
                unsigned int a24 = 0, b24 = 0, c24 = 0, d24 = 0;
                __cpuid_count(0x24u, 0, a24, b24, c24, d24);
                if ((b24 & 0xffu) > 0u) {
                    feats = enif_make_list_cell(env, make_bin(env, "avx10"), feats);
                }
            }
        }
    }

    if (max_ext >= 0x80000001u) {
        __cpuid(0x80000001u, eax, ebx, ecx, edx);
        if (ecx & (1u << 0)) feats = enif_make_list_cell(env, make_bin(env, "lahf_lm"), feats);
        if (ecx & (1u << 5)) feats = enif_make_list_cell(env, make_bin(env, "lzcnt"), feats);
    }

    *out_features = feats;
    *out_vlen_bits = vlen;
}
#endif

/* ---------------- macOS Probe (sysctlbyname + IOKit) ---------------- */

#if defined(__APPLE__)

static int sysctl_u64(const char *name, uint64_t *out) {
    unsigned char buf[8];
    size_t len = sizeof(buf);
    memset(buf, 0, sizeof(buf));
    if (sysctlbyname(name, buf, &len, NULL, 0) != 0) {
        return 0;
    }
    if (len == sizeof(uint64_t)) {
        uint64_t v = 0;
        memcpy(&v, buf, sizeof(v));
        *out = v;
        return 1;
    }
    if (len == sizeof(uint32_t)) {
        uint32_t v = 0;
        memcpy(&v, buf, sizeof(v));
        *out = (uint64_t)v;
        return 1;
    }
    return 0;
}

static int sysctl_str(const char *name, char *buf, size_t cap) {
    size_t len = cap > 0 ? cap - 1 : 0;
    if (len == 0) return 0;
    if (sysctlbyname(name, buf, &len, NULL, 0) != 0) {
        return 0;
    }
    if (len >= cap) len = cap - 1;
    buf[len] = '\0';
    while (len > 0 && buf[len - 1] == '\0') len--;
    return len > 0;
}

static int cf_to_u64(CFTypeRef ref, uint64_t *out) {
    if (!ref) return 0;
    CFTypeID tid = CFGetTypeID(ref);
    if (tid == CFNumberGetTypeID()) {
        int64_t val = 0;
        if (CFNumberGetValue((CFNumberRef)ref, kCFNumberSInt64Type, &val) && val >= 0) {
            *out = (uint64_t)val;
            return 1;
        }
        return 0;
    }
    if (tid == CFDataGetTypeID()) {
        CFIndex len = CFDataGetLength((CFDataRef)ref);
        const UInt8 *p = CFDataGetBytePtr((CFDataRef)ref);
        if (!p) return 0;
        if (len == 4) {
            uint32_t v = (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
            *out = (uint64_t)v;
            return 1;
        }
        if (len == 8) {
            uint64_t v = 0;
            for (int i = 0; i < 8; i++) v |= ((uint64_t)p[i] << (i * 8));
            *out = v;
            return 1;
        }
    }
    return 0;
}

static int cf_to_str(CFTypeRef ref, char *buf, size_t cap) {
    if (!ref || cap == 0) return 0;
    CFTypeID tid = CFGetTypeID(ref);
    if (tid == CFStringGetTypeID()) {
        if (CFStringGetCString((CFStringRef)ref, buf, (CFIndex)cap, kCFStringEncodingUTF8)) {
            return strlen(buf) > 0;
        }
        return 0;
    }
    if (tid == CFDataGetTypeID()) {
        CFIndex len = CFDataGetLength((CFDataRef)ref);
        const UInt8 *p = CFDataGetBytePtr((CFDataRef)ref);
        if (!p || len <= 0) return 0;
        size_t n = (size_t)len;
        if (n >= cap) n = cap - 1;
        memcpy(buf, p, n);
        buf[n] = '\0';
        while (n > 0 && buf[n - 1] == '\0') n--;
        return n > 0;
    }
    return 0;
}

static int is_cpu_node_name(const char *name) {
    if (strncmp(name, "cpu", 3) != 0) return 0;
    if (!isdigit((unsigned char)name[3])) return 0;
    for (const char *p = name + 3; *p != '\0'; p++) {
        if (!isdigit((unsigned char)*p)) return 0;
    }
    return 1;
}

static ERL_NIF_TERM probe_macos_iokit_cpus(ErlNifEnv *env) {
    ERL_NIF_TERM list = enif_make_list(env, 0);
    CFMutableDictionaryRef matching = IOServiceMatching("IOPlatformDevice");
    if (!matching) return list;

    io_iterator_t iter = 0;
    if (IOServiceGetMatchingServices(MACH_PORT_NULL, matching, &iter) != KERN_SUCCESS) {
        return list;
    }

    io_object_t entry;
    while ((entry = IOIteratorNext(iter)) != 0) {
        CFTypeRef name_ref = IORegistryEntryCreateCFProperty(entry, CFSTR("name"), kCFAllocatorDefault, 0);
        char name_buf[64];
        int match = (name_ref && cf_to_str(name_ref, name_buf, sizeof(name_buf)) && is_cpu_node_name(name_buf));
        if (name_ref) CFRelease(name_ref);

        if (match) {
            ERL_NIF_TERM cpu_map = enif_make_new_map(env);
            uint64_t val = 0;

            CFTypeRef lid_ref = IORegistryEntryCreateCFProperty(entry, CFSTR("logical-cpu-id"), kCFAllocatorDefault, 0);
            int has_lid = (lid_ref && cf_to_u64(lid_ref, &val));
            if (lid_ref) CFRelease(lid_ref);

            if (!has_lid) {
                CFTypeRef cid_ref = IORegistryEntryCreateCFProperty(entry, CFSTR("cpu-id"), kCFAllocatorDefault, 0);
                has_lid = (cid_ref && cf_to_u64(cid_ref, &val));
                if (cid_ref) CFRelease(cid_ref);
            }
            if (!has_lid) {
                val = (uint64_t)strtoull(name_buf + 3, NULL, 10);
            }
            map_put(env, &cpu_map, "id", enif_make_uint64(env, val));
            map_put(env, &cpu_map, "online", enif_make_atom(env, "true"));
            map_put(env, &cpu_map, "schedulable", enif_make_atom(env, "true"));

            CFTypeRef cl_ref = IORegistryEntryCreateCFProperty(entry, CFSTR("cluster-id"), kCFAllocatorDefault, 0);
            if (cl_ref && cf_to_u64(cl_ref, &val)) {
                map_put(env, &cpu_map, "cluster_id", enif_make_uint64(env, val));
            }
            if (cl_ref) CFRelease(cl_ref);

            CFTypeRef ct_ref = IORegistryEntryCreateCFProperty(entry, CFSTR("cluster-type"), kCFAllocatorDefault, 0);
            char ct_buf[32];
            if (ct_ref && cf_to_str(ct_ref, ct_buf, sizeof(ct_buf))) {
                map_put(env, &cpu_map, "cluster_type", make_bin(env, ct_buf));
            }
            if (ct_ref) CFRelease(ct_ref);

            CFTypeRef die_ref = IORegistryEntryCreateCFProperty(entry, CFSTR("die-id"), kCFAllocatorDefault, 0);
            if (die_ref && cf_to_u64(die_ref, &val)) {
                map_put(env, &cpu_map, "die_id", enif_make_uint64(env, val));
            }
            if (die_ref) CFRelease(die_ref);

            list = enif_make_list_cell(env, cpu_map, list);
        }

        IOObjectRelease(entry);
    }

    IOObjectRelease(iter);
    return list;
}

static int parse_pmgr_voltage_table_data(CFTypeRef ref, uint64_t *out_min_khz, uint64_t *out_max_khz) {
    if (!ref || CFGetTypeID(ref) != CFDataGetTypeID()) return 0;
    CFIndex len = CFDataGetLength((CFDataRef)ref);
    if (len < 8 || len > 4096 || (len % 8) != 0) return 0;
    const UInt8 *p = CFDataGetBytePtr((CFDataRef)ref);
    if (!p) return 0;

    size_t entries = (size_t)len / 8;
    size_t valid_count = 0;
    int unit_hz = -1; /* 1 = Hz, 0 = kHz */
    uint32_t prev_raw = 0;
    uint64_t min_khz = 0;
    uint64_t max_khz = 0;

    for (size_t i = 0; i < entries; i++) {
        const UInt8 *rec = p + i * 8;
        uint32_t raw_val = (uint32_t)rec[0]
            | ((uint32_t)rec[1] << 8)
            | ((uint32_t)rec[2] << 16)
            | ((uint32_t)rec[3] << 24);
        if (raw_val <= 1u) {
            /* Skip idle/off or placeholder entries like (0, 125) or (1, mV). */
            continue;
        }
        int entry_unit = -1;
        if (raw_val >= 50000000u) {
            entry_unit = 1; /* Hz: 50 MHz .. 4.294 GHz */
        } else if (raw_val >= 50000u && raw_val <= 20000000u) {
            entry_unit = 0; /* kHz: 50 MHz .. 20 GHz */
        } else {
            /* Values such as period/reciprocal divisors fall outside valid clock ranges. */
            return 0;
        }
        if (unit_hz < 0) {
            unit_hz = entry_unit;
        } else if (unit_hz != entry_unit) {
            return 0;
        }
        if (valid_count > 0 && raw_val < prev_raw) {
            /* Reject non-monotonic (e.g. descending period) tables. */
            return 0;
        }
        prev_raw = raw_val;
        uint64_t khz = unit_hz ? ((uint64_t)raw_val / 1000ULL) : (uint64_t)raw_val;
        if (valid_count == 0) {
            min_khz = khz;
        }
        max_khz = khz;
        valid_count++;
    }

    if (valid_count < 2 || min_khz == 0 || max_khz < min_khz) return 0;
    *out_min_khz = min_khz;
    *out_max_khz = max_khz;
    return 1;
}

static int parse_pmgr_voltage_states(
    io_object_t pmgr,
    unsigned int vs_idx,
    uint64_t *out_min_khz,
    uint64_t *out_max_khz
) {
    char key_buf[48];
    const char *suffixes[2] = {"", "-sram"};
    for (int s = 0; s < 2; s++) {
        snprintf(key_buf, sizeof(key_buf), "voltage-states%u%s", vs_idx, suffixes[s]);
        CFStringRef key = CFStringCreateWithCString(kCFAllocatorDefault, key_buf, kCFStringEncodingASCII);
        if (!key) continue;
        CFTypeRef ref = IORegistryEntryCreateCFProperty(pmgr, key, kCFAllocatorDefault, 0);
        CFRelease(key);
        if (!ref) continue;
        int ok = parse_pmgr_voltage_table_data(ref, out_min_khz, out_max_khz);
        CFRelease(ref);
        if (ok) return 1;
    }
    return 0;
}

static int is_cpu_pmgr_domain_name(const char *name) {
    return (strncmp(name, "ECPU", 4) == 0)
        || (strncmp(name, "MCPU", 4) == 0)
        || (strncmp(name, "PCPU", 4) == 0)
        || (strncmp(name, "SCPU", 4) == 0);
}

static ERL_NIF_TERM probe_macos_pmgr_domains(ErlNifEnv *env, int *out_found_pmgr) {
    ERL_NIF_TERM list = enif_make_list(env, 0);
    *out_found_pmgr = 0;
    CFMutableDictionaryRef matching = IOServiceNameMatching("pmgr");
    if (!matching) return list;

    io_object_t pmgr = IOServiceGetMatchingService(MACH_PORT_NULL, matching);
    if (!pmgr) return list;
    *out_found_pmgr = 1;

    /* 1. Self-describing acc-clusters: 8-byte records {vs_idx, cluster_id, ...} */
    CFTypeRef acc_ref = IORegistryEntryCreateCFProperty(pmgr, CFSTR("acc-clusters"), kCFAllocatorDefault, 0);
    if (acc_ref && CFGetTypeID(acc_ref) == CFDataGetTypeID()) {
        CFIndex len = CFDataGetLength((CFDataRef)acc_ref);
        const UInt8 *p = CFDataGetBytePtr((CFDataRef)acc_ref);
        if (p && len >= 8 && len <= 512 && (len % 8) == 0) {
            size_t cnt = (size_t)len / 8;
            for (size_t i = cnt; i > 0; i--) {
                const UInt8 *rec = p + (i - 1) * 8;
                unsigned int vs_idx = (unsigned int)rec[0];
                unsigned int cl_id = (unsigned int)rec[1];
                uint64_t min_khz = 0, max_khz = 0;
                if (parse_pmgr_voltage_states(pmgr, vs_idx, &min_khz, &max_khz)) {
                    ERL_NIF_TERM dm = enif_make_new_map(env);
                    map_put(env, &dm, "cluster_id", enif_make_uint(env, cl_id));
                    map_put(env, &dm, "min_freq_khz", enif_make_uint64(env, min_khz));
                    map_put(env, &dm, "max_freq_khz", enif_make_uint64(env, max_khz));
                    list = enif_make_list_cell(env, dm, list);
                }
            }
        }
    }

    /* 2. Self-describing perf-domains: 28-byte records {vs_idx, ..., char name[16]} */
    CFTypeRef pd_ref = IORegistryEntryCreateCFProperty(pmgr, CFSTR("perf-domains"), kCFAllocatorDefault, 0);
    if (pd_ref && CFGetTypeID(pd_ref) == CFDataGetTypeID()) {
        CFIndex len = CFDataGetLength((CFDataRef)pd_ref);
        const UInt8 *p = CFDataGetBytePtr((CFDataRef)pd_ref);
        if (p && len >= 28 && len <= 4096 && (len % 28) == 0) {
            size_t cnt = (size_t)len / 28;
            for (size_t i = cnt; i > 0; i--) {
                const UInt8 *rec = p + (i - 1) * 28;
                unsigned int vs_idx = (unsigned int)rec[0];
                char dname[17];
                memcpy(dname, rec + 12, 16);
                dname[16] = '\0';
                if (!is_cpu_pmgr_domain_name(dname)) continue;
                uint64_t min_khz = 0, max_khz = 0;
                if (parse_pmgr_voltage_states(pmgr, vs_idx, &min_khz, &max_khz)) {
                    ERL_NIF_TERM dm = enif_make_new_map(env);
                    map_put(env, &dm, "name", make_bin(env, dname));
                    map_put(env, &dm, "min_freq_khz", enif_make_uint64(env, min_khz));
                    map_put(env, &dm, "max_freq_khz", enif_make_uint64(env, max_khz));
                    list = enif_make_list_cell(env, dm, list);
                }
            }
        }
    }

    /* 3. Legacy fallback ONLY when neither acc-clusters nor perf-domains properties exist */
    if (acc_ref == NULL && pd_ref == NULL) {
        static const struct {
            unsigned int vs_idx;
            const char *name;
        } legacy_domains[2] = {
            {5u, "PCPU"},
            {1u, "ECPU"}
        };
        for (int i = 0; i < 2; i++) {
            uint64_t min_khz = 0, max_khz = 0;
            if (parse_pmgr_voltage_states(pmgr, legacy_domains[i].vs_idx, &min_khz, &max_khz)) {
                ERL_NIF_TERM dm = enif_make_new_map(env);
                map_put(env, &dm, "name", make_bin(env, legacy_domains[i].name));
                map_put(env, &dm, "min_freq_khz", enif_make_uint64(env, min_khz));
                map_put(env, &dm, "max_freq_khz", enif_make_uint64(env, max_khz));
                list = enif_make_list_cell(env, dm, list);
            }
        }
    }

    if (acc_ref) CFRelease(acc_ref);
    if (pd_ref) CFRelease(pd_ref);
    IOObjectRelease(pmgr);
    return list;
}

static ERL_NIF_TERM probe_macos(ErlNifEnv *env) {
    ERL_NIF_TERM root = enif_make_new_map(env);
    map_put(env, &root, "os", make_host_os(env));
    map_put(env, &root, "arch", make_host_arch(env));
    map_put(env, &root, "endian", make_host_endian(env));
    map_put(env, &root, "ptr_bits", enif_make_uint64(env, (uint64_t)(sizeof(void *) * 8)));

    char buf[256];
    uint64_t v = 0;

    if (sysctl_str("machdep.cpu.brand_string", buf, sizeof(buf))) {
        map_put(env, &root, "brand", make_bin(env, buf));
    }
    if (sysctl_str("machdep.cpu.vendor", buf, sizeof(buf))) {
        map_put(env, &root, "vendor", make_bin(env, buf));
    }

    if (sysctl_u64("hw.logicalcpu", &v)) map_put(env, &root, "logical_cpus", enif_make_uint64(env, v));
    if (sysctl_u64("hw.physicalcpu", &v)) map_put(env, &root, "physical_cores", enif_make_uint64(env, v));
    if (sysctl_u64("hw.packages", &v)) map_put(env, &root, "packages", enif_make_uint64(env, v));
    if (sysctl_u64("hw.pagesize", &v)) map_put(env, &root, "page_size", enif_make_uint64(env, v));
    if (sysctl_u64("hw.cachelinesize", &v)) map_put(env, &root, "cache_line_size", enif_make_uint64(env, v));
    if (sysctl_u64("hw.l1icachesize", &v)) map_put(env, &root, "l1i_bytes", enif_make_uint64(env, v));
    if (sysctl_u64("hw.l1dcachesize", &v)) map_put(env, &root, "l1d_bytes", enif_make_uint64(env, v));
    if (sysctl_u64("hw.l2cachesize", &v)) map_put(env, &root, "l2_bytes", enif_make_uint64(env, v));
    if (sysctl_u64("hw.l3cachesize", &v)) map_put(env, &root, "l3_bytes", enif_make_uint64(env, v));

    /* Perflevels via sysctlbyname("hw.perflevel<i>.*") */
    uint64_t nperf = 0;
    ERL_NIF_TERM perf_list = enif_make_list(env, 0);
    if (sysctl_u64("hw.nperflevels", &nperf) && nperf > 0 && nperf <= 16) {
        for (uint64_t i = nperf; i > 0; i--) {
            uint64_t idx = i - 1;
            ERL_NIF_TERM pm = enif_make_new_map(env);
            char key[96];
            map_put(env, &pm, "index", enif_make_uint64(env, idx));

            snprintf(key, sizeof(key), "hw.perflevel%llu.name", (unsigned long long)idx);
            if (sysctl_str(key, buf, sizeof(buf))) {
                map_put(env, &pm, "name", make_bin(env, buf));
            }
            snprintf(key, sizeof(key), "hw.perflevel%llu.physicalcpu", (unsigned long long)idx);
            if (sysctl_u64(key, &v)) map_put(env, &pm, "physical_cores", enif_make_uint64(env, v));
            snprintf(key, sizeof(key), "hw.perflevel%llu.logicalcpu", (unsigned long long)idx);
            if (sysctl_u64(key, &v)) map_put(env, &pm, "logical_cpus", enif_make_uint64(env, v));
            snprintf(key, sizeof(key), "hw.perflevel%llu.l1icachesize", (unsigned long long)idx);
            if (sysctl_u64(key, &v)) map_put(env, &pm, "l1i_bytes", enif_make_uint64(env, v));
            snprintf(key, sizeof(key), "hw.perflevel%llu.l1dcachesize", (unsigned long long)idx);
            if (sysctl_u64(key, &v)) map_put(env, &pm, "l1d_bytes", enif_make_uint64(env, v));
            snprintf(key, sizeof(key), "hw.perflevel%llu.l2cachesize", (unsigned long long)idx);
            if (sysctl_u64(key, &v)) map_put(env, &pm, "l2_bytes", enif_make_uint64(env, v));
            snprintf(key, sizeof(key), "hw.perflevel%llu.cpusperl2", (unsigned long long)idx);
            if (sysctl_u64(key, &v)) map_put(env, &pm, "cpus_per_l2", enif_make_uint64(env, v));

            perf_list = enif_make_list_cell(env, pm, perf_list);
        }
    }
    map_put(env, &root, "darwin_perf_levels", perf_list);
    map_put(env, &root, "darwin_iokit_cpus", probe_macos_iokit_cpus(env));
    {
        int found_pmgr = 0;
        ERL_NIF_TERM pmgr_domains = probe_macos_pmgr_domains(env, &found_pmgr);
        map_put(env, &root, "darwin_pmgr_domains", pmgr_domains);
        if (!found_pmgr) {
            /* Intel Macs expose a genuine DVFS range only when min < max; when min == max
               macOS only reports nominal base clock rather than boost/turbo frequency. */
            uint64_t fmin = 0, fmax = 0;
            if (sysctl_u64("hw.cpufrequency_min", &fmin) && sysctl_u64("hw.cpufrequency_max", &fmax)
                && fmin >= 50000000ULL && (fmax / 1000ULL) > (fmin / 1000ULL)) {
                map_put(env, &root, "darwin_cpu_min_freq_khz", enif_make_uint64(env, fmin / 1000ULL));
                map_put(env, &root, "darwin_cpu_max_freq_khz", enif_make_uint64(env, fmax / 1000ULL));
            }
        }
    }

    /* ISA feature flags */
#if defined(__aarch64__)
    static const struct {
        const char *oid;
        const char *feat;
    } arm_oids[] = {
        {"hw.optional.neon", "neon"},
        {"hw.optional.arm.FEAT_FP16", "fp16"},
        {"hw.optional.neon_fp16", "fp16"},
        {"hw.optional.arm.FEAT_DotProd", "dotprod"},
        {"hw.optional.arm.FEAT_LSE", "lse"},
        {"hw.optional.arm.FEAT_LSE2", "lse2"},
        {"hw.optional.arm.FEAT_BF16", "bf16"},
        {"hw.optional.arm.FEAT_EBF16", "ebf16"},
        {"hw.optional.arm.FEAT_I8MM", "i8mm"},
        {"hw.optional.arm.FEAT_FHM", "fhm"},
        {"hw.optional.arm.FEAT_FCMA", "fcma"},
        {"hw.optional.arm.FEAT_JSCVT", "jscvt"},
        {"hw.optional.arm.FEAT_LRCPC", "rcpc"},
        {"hw.optional.arm.FEAT_LRCPC2", "rcpc2"},
        {"hw.optional.arm.FEAT_CRC32", "crc32"},
        {"hw.optional.armv8_crc32", "crc32"},
        {"hw.optional.arm.FEAT_AES", "aes"},
        {"hw.optional.arm.FEAT_PMULL", "pmull"},
        {"hw.optional.arm.FEAT_SHA1", "sha1"},
        {"hw.optional.arm.FEAT_SHA256", "sha2"},
        {"hw.optional.arm.FEAT_SHA3", "sha3"},
        {"hw.optional.arm.FEAT_SHA512", "sha512"},
        {"hw.optional.arm.FEAT_BTI", "bti"},
        {"hw.optional.arm.FEAT_PAuth", "paca"},
        {"hw.optional.arm.FEAT_PAuth2", "pauth2"},
        {"hw.optional.arm.FEAT_FPAC", "fpac"},
        {"hw.optional.arm.FEAT_MTE", "mte"},
        {"hw.optional.arm.FEAT_MTE2", "mte2"},
        {"hw.optional.arm.FEAT_MTE3", "mte3"},
        {"hw.optional.arm.FEAT_MTE4", "mte4"},
        {"hw.optional.arm.FEAT_SVE", "sve"},
        {"hw.optional.arm.FEAT_SVE2", "sve2"},
        {"hw.optional.arm.FEAT_SVE_B16B16", "sve_b16b16"},
        {"hw.optional.arm.FEAT_SME", "sme"},
        {"hw.optional.arm.FEAT_SME2", "sme2"},
        {"hw.optional.arm.FEAT_SME2p1", "sme2p1"},
        {"hw.optional.arm.FEAT_SME_F64F64", "sme_f64f64"},
        {"hw.optional.arm.FEAT_SME_I16I64", "sme_i16i64"},
        {"hw.optional.arm.FEAT_SME_F16F16", "sme_f16f16"},
        {"hw.optional.arm.FEAT_SME_B16B16", "sme_b16b16"},
        {"hw.optional.arm.SME_I8I32", "sme_i8i32"},
        {"hw.optional.arm.SME_I16I32", "sme_i16i32"},
        {"hw.optional.arm.SME_BI32I32", "sme_bi32i32"},
        {"hw.optional.arm.SME_F16F32", "sme_f16f32"},
        {"hw.optional.arm.SME_B16F32", "sme_b16f32"},
        {"hw.optional.arm.SME_F32F32", "sme_f32f32"},
        {"hw.optional.arm.FEAT_SME_F8F16", "sme_f8f16"},
        {"hw.optional.arm.FEAT_SME_F8F32", "sme_f8f32"},
        {"hw.optional.arm.FEAT_SME_LUTv2", "sme_lutv2"},
        {"hw.optional.arm.FEAT_FP8", "fp8"},
        {"hw.optional.arm.FEAT_FPMR", "fpmr"},
        {"hw.optional.arm.FEAT_LUT", "lut"},
        {"hw.optional.arm.FEAT_FAMINMAX", "faminmax"},
        {"hw.optional.arm.FEAT_F32MM", "f32mm"},
        {"hw.optional.arm.FEAT_F64MM", "f64mm"},
        {"hw.optional.arm.FEAT_RDM", "rdm"},
        {"hw.optional.arm.FEAT_DPB", "dpb"},
        {"hw.optional.arm.FEAT_DPB2", "dpb2"},
        {"hw.optional.arm.FEAT_AFP", "afp"},
        {"hw.optional.arm.FEAT_RPRES", "rpres"},
        {"hw.optional.arm.FEAT_CSSC", "cssc"},
        {"hw.optional.arm.FEAT_HBC", "hbc"},
        {"hw.optional.arm.FEAT_WFxT", "wfxt"},
        {"hw.optional.arm.FEAT_DIT", "dit"},
        {"hw.optional.arm.FEAT_SB", "sb"},
        {"hw.optional.arm.FEAT_SSBS", "ssbs"},
        {"hw.optional.arm.FEAT_FlagM", "flagm"},
        {"hw.optional.arm.FEAT_FlagM2", "flagm2"},
        {"hw.optional.arm.FEAT_FRINTTS", "frintts"}
    };

    ERL_NIF_TERM feats = enif_make_list(env, 0);
    for (size_t i = 0; i < sizeof(arm_oids) / sizeof(arm_oids[0]); i++) {
        if (sysctl_u64(arm_oids[i].oid, &v) && v != 0) {
            feats = enif_make_list_cell(env, make_bin(env, arm_oids[i].feat), feats);
        }
    }
    map_put(env, &root, "isa_features", feats);

    ERL_NIF_TERM vext = enif_make_list(env, 0);
    if (sysctl_u64("hw.optional.amx_version", &v) && v > 0) {
        char amx_str[32];
        snprintf(amx_str, sizeof(amx_str), "apple.amx_v%llu", (unsigned long long)v);
        vext = enif_make_list_cell(env, make_bin(env, amx_str), vext);
    }
    map_put(env, &root, "vendor_extensions", vext);

    /* NEON 128-bit vector width; separate SME streaming vector length */
    map_put(env, &root, "vlen_bits", enif_make_uint64(env, 128));
    if (sysctl_u64("hw.optional.arm.sme_max_svl_b", &v) && v > 0) {
        map_put(env, &root, "sme_svl_bits", enif_make_uint64(env, v * 8));
    }
    {
        uint64_t cntfrq = read_arm64_cntfrq_hz();
        if (cntfrq > 0) {
            map_put(env, &root, "cntfrq_hz", enif_make_uint64(env, cntfrq));
        }
    }
#elif defined(__x86_64__)
    ERL_NIF_TERM x_vendor = enif_make_atom(env, "undefined");
    ERL_NIF_TERM x_brand = enif_make_atom(env, "undefined");
    ERL_NIF_TERM x_feats = enif_make_list(env, 0);
    uint64_t x_vlen = 128;
    /* XNU enables AVX-512 XCR0 state lazily on first instruction; query hw.optional.avx512f
       and treat AVX-512 as OS-enabled when true so all CPUID AVX-512 leaves are preserved. */
    int darwin_avx512 = (sysctl_u64("hw.optional.avx512f", &v) && v != 0) ? 1 : 0;
    probe_x86_cpuid(env, darwin_avx512, &x_vendor, &x_brand, &x_feats, &x_vlen);
    if (!enif_is_atom(env, x_vendor)) map_put(env, &root, "vendor", x_vendor);
    if (!enif_is_atom(env, x_brand)) map_put(env, &root, "brand", x_brand);
    map_put(env, &root, "isa_features", x_feats);
    map_put(env, &root, "vendor_extensions", enif_make_list(env, 0));
    map_put(env, &root, "vlen_bits", enif_make_uint64(env, x_vlen));
#endif

    return enif_make_tuple2(env, enif_make_atom(env, "ok"), root);
}

#endif /* __APPLE__ */

/* ---------------- Linux Probe (sysfs + affinity + auxv/CPUID + cgroup) ---------------- */

#if defined(__linux__)

static char *read_file_alloc(const char *path, size_t max_bytes) {
    if (!path || max_bytes == 0) return NULL;
    FILE *f = fopen(path, "r");
    if (!f) return NULL;

    size_t cap = 256;
    if (cap > max_bytes + 1) cap = max_bytes + 1;
    size_t len = 0;
    char *buf = (char *)malloc(cap);
    if (!buf) {
        fclose(f);
        return NULL;
    }

    for (;;) {
        if (len + 1 >= cap) {
            if (len >= max_bytes) break;
            size_t ncap = cap * 2;
            if (ncap > max_bytes + 1) ncap = max_bytes + 1;
            char *nb = (char *)realloc(buf, ncap);
            if (!nb) {
                free(buf);
                fclose(f);
                return NULL;
            }
            buf = nb;
            cap = ncap;
        }
        size_t want = (cap - 1) - len;
        size_t r = fread(buf + len, 1, want, f);
        len += r;
        if (r == 0) break;
    }
    fclose(f);

    buf[len] = '\0';
    while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r' ||
                       buf[len - 1] == ' '  || buf[len - 1] == '\t')) {
        buf[--len] = '\0';
    }
    if (len == 0) {
        free(buf);
        return NULL;
    }
    return buf;
}

static int read_file_str(const char *path, char *buf, size_t cap) {
    if (!path || !buf || cap == 0) return 0;
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    size_t n = fread(buf, 1, cap - 1, f);
    if (ferror(f)) {
        fclose(f);
        return 0;
    }
    fclose(f);
    buf[n] = '\0';
    while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r' || buf[n - 1] == ' ' || buf[n - 1] == '\t')) {
        buf[--n] = '\0';
    }
    return n > 0;
}

static int read_file_dt_str(const char *path, char *buf, size_t cap) {
    if (!path || !buf || cap == 0) return 0;
    int fd;
    do {
        fd = open(path, O_RDONLY | O_CLOEXEC);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) return 0;
    size_t n = 0;
    size_t max_read = cap - 1;
    while (n < max_read) {
        ssize_t r = read(fd, buf + n, max_read - n);
        if (r < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return 0;
        }
        if (r == 0) break;
        n += (size_t)r;
    }
    close(fd);
    buf[n] = '\0';
    /* Device-tree string properties are NUL-terminated; stop at the first NUL. */
    size_t len = 0;
    while (len < n && buf[len] != '\0') len++;
    buf[len] = '\0';
    size_t start = 0;
    while (start < len && (buf[start] == ' ' || buf[start] == '\t' || buf[start] == '\r' || buf[start] == '\n')) {
        start++;
    }
    while (len > start && (buf[len - 1] == ' ' || buf[len - 1] == '\t' || buf[len - 1] == '\r' || buf[len - 1] == '\n')) {
        len--;
    }
    size_t out_len = len - start;
    if (out_len == 0) return 0;
    if (start > 0) memmove(buf, buf + start, out_len);
    buf[out_len] = '\0';
    return 1;
}

static uint32_t max_id_in_cpulist(const char *s) {
    uint32_t max_id = 0;
    if (!s) return 0;
    const char *p = s;
    while (*p) {
        while (*p == ' ' || *p == ',' || *p == '\t' || *p == '-') p++;
        if (!isdigit((unsigned char)*p)) break;
        char *end = NULL;
        unsigned long v = strtoul(p, &end, 10);
        if (end == p) break;
        if (v > 65535ul) v = 65535ul;
        if ((uint32_t)v > max_id) max_id = (uint32_t)v;
        p = end;
    }
    return max_id;
}

static int read_file_i64(const char *path, int64_t *out) {
    char buf[64];
    if (!read_file_str(path, buf, sizeof(buf))) return 0;
    char *end = NULL;
    errno = 0;
    long long v = strtoll(buf, &end, 0);
    if (errno != 0 || end == buf) return 0;
    *out = (int64_t)v;
    return 1;
}

static int read_file_u64(const char *path, uint64_t *out) {
    char buf[64];
    if (!read_file_str(path, buf, sizeof(buf))) return 0;
    char *end = NULL;
    errno = 0;
    unsigned long long v = strtoull(buf, &end, 0);
    if (errno != 0 || end == buf) return 0;
    *out = (uint64_t)v;
    return 1;
}

static int cmp_u32(const void *a, const void *b) {
    uint32_t ua = *(const uint32_t *)a;
    uint32_t ub = *(const uint32_t *)b;
    return (ua < ub) ? -1 : (ua > ub ? 1 : 0);
}

static uint32_t *scan_cpu_ids(size_t *out_count, uint32_t *out_max_id) {
    *out_count = 0;
    *out_max_id = 0;
    DIR *d = opendir("/sys/devices/system/cpu");
    if (!d) return NULL;

    size_t cap = 32;
    size_t cnt = 0;
    uint32_t *ids = (uint32_t *)malloc(cap * sizeof(uint32_t));
    if (!ids) {
        closedir(d);
        return NULL;
    }

    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        const char *name = ent->d_name;
        if (strncmp(name, "cpu", 3) != 0 || !isdigit((unsigned char)name[3])) continue;
        const char *p = name + 3;
        int all_digits = 1;
        while (*p) {
            if (!isdigit((unsigned char)*p)) {
                all_digits = 0;
                break;
            }
            p++;
        }
        if (!all_digits) continue;
        unsigned long id = strtoul(name + 3, NULL, 10);
        if (id > 65535ul) continue;
        if (cnt == cap) {
            size_t ncap = cap * 2;
            uint32_t *nids = (uint32_t *)realloc(ids, ncap * sizeof(uint32_t));
            if (!nids) {
                free(ids);
                closedir(d);
                return NULL;
            }
            ids = nids;
            cap = ncap;
        }
        ids[cnt++] = (uint32_t)id;
        if ((uint32_t)id > *out_max_id) *out_max_id = (uint32_t)id;
    }
    closedir(d);

    if (cnt > 1) {
        qsort(ids, cnt, sizeof(uint32_t), cmp_u32);
    }
    *out_count = cnt;
    return ids;
}

static ERL_NIF_TERM parse_cpulist_to_erl(ErlNifEnv *env, const char *s) {
    /* Parse Linux cpulist like "0-3,6,8-9" into an ascending list of integers. */
    if (!s || *s == '\0') return enif_make_list(env, 0);
    size_t cap = 32;
    size_t cnt = 0;
    uint32_t *vals = (uint32_t *)malloc(cap * sizeof(uint32_t));
    if (!vals) return enif_make_list(env, 0);

    const char *p = s;
    while (*p) {
        while (*p == ' ' || *p == ',' || *p == '\t') p++;
        if (!isdigit((unsigned char)*p)) break;
        char *end = NULL;
        unsigned long a = strtoul(p, &end, 10);
        unsigned long b = a;
        p = end;
        if (*p == '-') {
            p++;
            if (isdigit((unsigned char)*p)) {
                b = strtoul(p, &end, 10);
                p = end;
            }
        }
        if (b < a) b = a;
        if (b > 65535ul) b = 65535ul;
        for (unsigned long v = a; v <= b; v++) {
            if (cnt == cap) {
                size_t ncap = cap * 2;
                uint32_t *nv = (uint32_t *)realloc(vals, ncap * sizeof(uint32_t));
                if (!nv) {
                    free(vals);
                    return enif_make_list(env, 0);
                }
                vals = nv;
                cap = ncap;
            }
            vals[cnt++] = (uint32_t)v;
        }
    }

    ERL_NIF_TERM list = enif_make_list(env, 0);
    for (size_t i = cnt; i > 0; i--) {
        list = enif_make_list_cell(env, enif_make_uint(env, vals[i - 1]), list);
    }
    free(vals);
    return list;
}

static ERL_NIF_TERM probe_linux_numa(ErlNifEnv *env) {
    ERL_NIF_TERM nodes = enif_make_list(env, 0);
    DIR *d = opendir("/sys/devices/system/node");
    if (!d) return nodes;

    size_t cap = 8, cnt = 0;
    uint32_t *nids = (uint32_t *)malloc(cap * sizeof(uint32_t));
    if (!nids) {
        closedir(d);
        return nodes;
    }

    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (strncmp(ent->d_name, "node", 4) != 0 || !isdigit((unsigned char)ent->d_name[4])) continue;
        const char *p = ent->d_name + 4;
        int ok = 1;
        while (*p) {
            if (!isdigit((unsigned char)*p)) {
                ok = 0;
                break;
            }
            p++;
        }
        if (!ok) continue;
        unsigned long id = strtoul(ent->d_name + 4, NULL, 10);
        if (id > 1024ul) continue;
        if (cnt == cap) {
            size_t ncap = cap * 2;
            uint32_t *tmp = (uint32_t *)realloc(nids, ncap * sizeof(uint32_t));
            if (!tmp) {
                free(nids);
                closedir(d);
                return nodes;
            }
            nids = tmp;
            cap = ncap;
        }
        nids[cnt++] = (uint32_t)id;
    }
    closedir(d);
    if (cnt > 1) qsort(nids, cnt, sizeof(uint32_t), cmp_u32);

    for (size_t i = cnt; i > 0; i--) {
        uint32_t nid = nids[i - 1];
        char path[160];
        ERL_NIF_TERM nm = enif_make_new_map(env);
        map_put(env, &nm, "id", enif_make_uint(env, nid));

        snprintf(path, sizeof(path), "/sys/devices/system/node/node%u/cpulist", nid);
        char *cpulist_str = read_file_alloc(path, 262144);
        if (cpulist_str) {
            map_put(env, &nm, "cpu_ids", parse_cpulist_to_erl(env, cpulist_str));
            free(cpulist_str);
        } else {
            map_put(env, &nm, "cpu_ids", enif_make_list(env, 0));
        }

        snprintf(path, sizeof(path), "/sys/devices/system/node/node%u/distance", nid);
        char *dist_str = read_file_alloc(path, 65536);
        if (dist_str) {
            ERL_NIF_TERM dists = enif_make_list(env, 0);
            size_t dcap = 16;
            size_t dcnt = 0;
            uint32_t *dvals = (uint32_t *)malloc(dcap * sizeof(uint32_t));
            if (dvals) {
                const char *p = dist_str;
                while (*p) {
                    while (*p == ' ' || *p == '\t') p++;
                    if (!isdigit((unsigned char)*p)) break;
                    char *end = NULL;
                    unsigned long dv = strtoul(p, &end, 10);
                    if (end == p) break;
                    if (dcnt == dcap) {
                        size_t ndcap = dcap * 2;
                        uint32_t *tmp = (uint32_t *)realloc(dvals, ndcap * sizeof(uint32_t));
                        if (!tmp) break;
                        dvals = tmp;
                        dcap = ndcap;
                    }
                    dvals[dcnt++] = (uint32_t)dv;
                    p = end;
                }
                for (size_t j = dcnt; j > 0; j--) {
                    dists = enif_make_list_cell(env, enif_make_uint(env, dvals[j - 1]), dists);
                }
                free(dvals);
                map_put(env, &nm, "distances", dists);
            }
            free(dist_str);
        }
        nodes = enif_make_list_cell(env, nm, nodes);
    }

    free(nids);
    return nodes;
}

static int parse_cgroup_rel_path(const char *cg_buf, int want_v2, char *out, size_t out_cap) {
    if (!cg_buf || !out || out_cap == 0) return 0;
    out[0] = '\0';
    const char *line = cg_buf;
    while (*line) {
        const char *nl = strchr(line, '\n');
        size_t line_len = nl ? (size_t)(nl - line) : strlen(line);
        while (line_len > 0 && line[line_len - 1] == '\r') line_len--;

        if (want_v2) {
            if (line_len >= 3 && strncmp(line, "0::", 3) == 0) {
                size_t plen = line_len - 3;
                if (plen >= out_cap) plen = out_cap - 1;
                memcpy(out, line + 3, plen);
                out[plen] = '\0';
                return 1;
            }
        } else {
            /* cgroup v1 line: "<id>:<controllers>:<path>" */
            const char *c1 = (const char *)memchr(line, ':', line_len);
            if (c1) {
                size_t rem = line_len - (size_t)(c1 + 1 - line);
                const char *c2 = (const char *)memchr(c1 + 1, ':', rem);
                if (c2) {
                    size_t ctrl_len = (size_t)(c2 - (c1 + 1));
                    const char *tok = c1 + 1;
                    const char *ctrl_end = c2;
                    int has_cpu = 0;
                    while (tok < ctrl_end) {
                        const char *comma = (const char *)memchr(tok, ',', (size_t)(ctrl_end - tok));
                        size_t tlen = comma ? (size_t)(comma - tok) : (size_t)(ctrl_end - tok);
                        if (tlen == 3 && memcmp(tok, "cpu", 3) == 0) {
                            has_cpu = 1;
                            break;
                        }
                        if (!comma) break;
                        tok = comma + 1;
                    }
                    if (has_cpu && ctrl_len > 0) {
                        size_t plen = line_len - (size_t)(c2 + 1 - line);
                        if (plen >= out_cap) plen = out_cap - 1;
                        memcpy(out, c2 + 1, plen);
                        out[plen] = '\0';
                        return 1;
                    }
                }
            }
        }
        if (!nl) break;
        line = nl + 1;
    }
    return 0;
}

static void probe_linux_cgroup(ErlNifEnv *env, ERL_NIF_TERM *root) {
    char *cg_buf = read_file_alloc("/proc/self/cgroup", 65536);
    char cg_v2_rel[1024] = "";
    char cg_v1_cpu_rel[1024] = "";
    int has_v2 = 0;
    int has_v1_cpu = 0;

    if (cg_buf) {
        has_v2 = parse_cgroup_rel_path(cg_buf, 1, cg_v2_rel, sizeof(cg_v2_rel));
        has_v1_cpu = parse_cgroup_rel_path(cg_buf, 0, cg_v1_cpu_rel, sizeof(cg_v1_cpu_rel));
        free(cg_buf);
    }

    int have_best = 0;
    int64_t best_q = 0;
    int64_t best_p = 1;

    /* Walk cgroup v2 hierarchy from leaf up to /sys/fs/cgroup to find tightest cpu.max */
    if (has_v2) {
        char cur[1024];
        snprintf(cur, sizeof(cur), "%s", cg_v2_rel);
        for (int depth = 0; depth < 64; depth++) {
            char path[1280];
            char buf[128];
            if (cur[0] == '\0' || strcmp(cur, "/") == 0) {
                snprintf(path, sizeof(path), "/sys/fs/cgroup/cpu.max");
            } else {
                snprintf(path, sizeof(path), "/sys/fs/cgroup%s/cpu.max", cur);
            }
            if (read_file_str(path, buf, sizeof(buf)) && strncmp(buf, "max", 3) != 0) {
                long long q = 0, p = 0;
                if (sscanf(buf, "%lld %lld", &q, &p) == 2 && q > 0 && p > 0) {
                    if (!have_best || ((double)q / (double)p) < ((double)best_q / (double)best_p)) {
                        best_q = (int64_t)q;
                        best_p = (int64_t)p;
                        have_best = 1;
                    }
                }
            }
            if (cur[0] == '\0' || strcmp(cur, "/") == 0) break;
            char *slash = strrchr(cur, '/');
            if (!slash || slash == cur) {
                cur[0] = '\0';
            } else {
                *slash = '\0';
            }
        }
    }

    /* Fallback to cgroup v1 walking leaf up to /sys/fs/cgroup/cpu */
    if (!have_best) {
        char cur[1024];
        if (has_v1_cpu) {
            snprintf(cur, sizeof(cur), "%s", cg_v1_cpu_rel);
        } else {
            cur[0] = '\0';
        }
        for (int depth = 0; depth < 64; depth++) {
            char qpath[1280], ppath[1280];
            if (cur[0] == '\0' || strcmp(cur, "/") == 0) {
                snprintf(qpath, sizeof(qpath), "/sys/fs/cgroup/cpu/cpu.cfs_quota_us");
                snprintf(ppath, sizeof(ppath), "/sys/fs/cgroup/cpu/cpu.cfs_period_us");
            } else {
                snprintf(qpath, sizeof(qpath), "/sys/fs/cgroup/cpu%s/cpu.cfs_quota_us", cur);
                snprintf(ppath, sizeof(ppath), "/sys/fs/cgroup/cpu%s/cpu.cfs_period_us", cur);
            }
            int64_t q = 0, p = 0;
            if (read_file_i64(qpath, &q) && read_file_i64(ppath, &p) && q > 0 && p > 0) {
                if (!have_best || ((double)q / (double)p) < ((double)best_q / (double)best_p)) {
                    best_q = q;
                    best_p = p;
                    have_best = 1;
                }
            }
            if (cur[0] == '\0' || strcmp(cur, "/") == 0) break;
            char *slash = strrchr(cur, '/');
            if (!slash || slash == cur) {
                cur[0] = '\0';
            } else {
                *slash = '\0';
            }
        }
    }

    if (have_best) {
        ERL_NIF_TERM qm = enif_make_new_map(env);
        map_put(env, &qm, "quota_us", enif_make_int64(env, best_q));
        map_put(env, &qm, "period_us", enif_make_int64(env, best_p));
        map_put(env, root, "cgroup_cpu_quota", qm);
    }

    if (has_v2) {
        char cur[1024];
        snprintf(cur, sizeof(cur), "%s", cg_v2_rel);
        for (int depth = 0; depth < 64; depth++) {
            char path[1280];
            if (cur[0] == '\0' || strcmp(cur, "/") == 0) {
                snprintf(path, sizeof(path), "/sys/fs/cgroup/cpuset.cpus.effective");
            } else {
                snprintf(path, sizeof(path), "/sys/fs/cgroup%s/cpuset.cpus.effective", cur);
            }
            char *cs = read_file_alloc(path, 262144);
            if (cs) {
                map_put(env, root, "cgroup_cpuset", parse_cpulist_to_erl(env, cs));
                free(cs);
                break;
            }
            if (cur[0] == '\0' || strcmp(cur, "/") == 0) break;
            char *slash = strrchr(cur, '/');
            if (!slash || slash == cur) {
                cur[0] = '\0';
            } else {
                *slash = '\0';
            }
        }
    }
}

static ERL_NIF_TERM read_proc_cpuinfo(ErlNifEnv *env) {
    FILE *f = fopen("/proc/cpuinfo", "rb");
    if (!f) return make_bin(env, "");

    size_t cap = 16384;
    size_t len = 0;
    char *buf = (char *)malloc(cap);
    if (!buf) {
        fclose(f);
        return make_bin(env, "");
    }
    int truncated = 0;
    int io_err = 0;
    const size_t max_cap = 4 * 1024 * 1024;
    for (;;) {
        if (len == cap) {
            if (cap >= max_cap) {
                int next_ch = fgetc(f);
                if (ferror(f)) {
                    io_err = 1;
                } else if (next_ch != EOF) {
                    truncated = 1;
                }
                break;
            }
            size_t ncap = cap * 2;
            if (ncap > max_cap) ncap = max_cap;
            char *nb = (char *)realloc(buf, ncap);
            if (!nb) {
                int next_ch = fgetc(f);
                if (ferror(f)) {
                    io_err = 1;
                } else if (next_ch != EOF) {
                    truncated = 1;
                }
                break;
            }
            buf = nb;
            cap = ncap;
        }
        size_t r = fread(buf + len, 1, cap - len, f);
        len += r;
        if (ferror(f)) {
            io_err = 1;
            break;
        }
        if (r == 0) break;
    }
    fclose(f);
    if (io_err) {
        free(buf);
        return make_bin(env, "");
    }
    if (truncated) {
        /* Discard any trailing partial CPU block (LF or CRLF) so cross-core
           feature intersection never sees a bisected block or token. */
        size_t cut = 0;
        for (size_t i = len; i > 1; i--) {
            size_t idx = i - 1;
            if (buf[idx] == '\n' &&
                (buf[idx - 1] == '\n' ||
                 (buf[idx - 1] == '\r' && idx >= 2 && buf[idx - 2] == '\n'))) {
                cut = idx + 1;
                break;
            }
        }
        len = cut;
    }
    ERL_NIF_TERM bin = make_bin_len(env, buf, len);
    free(buf);
    return bin;
}

#if defined(__riscv)

#ifndef SYS_riscv_hwprobe
#define SYS_riscv_hwprobe 258
#endif

#ifndef AT_HWCAP
#define AT_HWCAP 16
#endif
#ifndef AT_L1I_CACHESIZE
#define AT_L1I_CACHESIZE 40
#endif
#ifndef AT_L1I_CACHEGEOMETRY
#define AT_L1I_CACHEGEOMETRY 41
#endif
#ifndef AT_L1D_CACHESIZE
#define AT_L1D_CACHESIZE 42
#endif
#ifndef AT_L1D_CACHEGEOMETRY
#define AT_L1D_CACHEGEOMETRY 43
#endif
#ifndef AT_L2_CACHESIZE
#define AT_L2_CACHESIZE 44
#endif
#ifndef AT_L2_CACHEGEOMETRY
#define AT_L2_CACHEGEOMETRY 45
#endif

/* Local definitions mirroring Linux arch/riscv/include/uapi/asm/hwprobe.h
   so compilation never depends on newer userspace kernel headers. */
struct silico_riscv_hwprobe {
    int64_t key;
    uint64_t value;
};

#define SILICO_HWPROBE_KEY_MVENDORID         0
#define SILICO_HWPROBE_KEY_MARCHID           1
#define SILICO_HWPROBE_KEY_MIMPID            2
#define SILICO_HWPROBE_KEY_BASE_BEHAVIOR     3
#define SILICO_HWPROBE_KEY_IMA_EXT_0         4
#define SILICO_HWPROBE_KEY_CPUPERF_0         5
#define SILICO_HWPROBE_KEY_ZICBOZ_BLOCK_SIZE 6
#define SILICO_HWPROBE_KEY_IMA_EXT_1         16

#define SILICO_HWPROBE_BASE_BEHAVIOR_IMA     (1ULL << 0)

#define SILICO_HWPROBE_IMA_FD                (1ULL << 0)
#define SILICO_HWPROBE_IMA_C                 (1ULL << 1)
#define SILICO_HWPROBE_IMA_V                 (1ULL << 2)
#define SILICO_HWPROBE_EXT_ZBA               (1ULL << 3)
#define SILICO_HWPROBE_EXT_ZBB               (1ULL << 4)
#define SILICO_HWPROBE_EXT_ZBS               (1ULL << 5)
#define SILICO_HWPROBE_EXT_ZICBOZ            (1ULL << 6)
#define SILICO_HWPROBE_EXT_ZBC               (1ULL << 7)
#define SILICO_HWPROBE_EXT_ZBKB              (1ULL << 8)
#define SILICO_HWPROBE_EXT_ZBKC              (1ULL << 9)
#define SILICO_HWPROBE_EXT_ZBKX              (1ULL << 10)
#define SILICO_HWPROBE_EXT_ZKND              (1ULL << 11)
#define SILICO_HWPROBE_EXT_ZKNE              (1ULL << 12)
#define SILICO_HWPROBE_EXT_ZKNH              (1ULL << 13)
#define SILICO_HWPROBE_EXT_ZKSED             (1ULL << 14)
#define SILICO_HWPROBE_EXT_ZKSH              (1ULL << 15)
#define SILICO_HWPROBE_EXT_ZKT               (1ULL << 16)
#define SILICO_HWPROBE_EXT_ZVBB              (1ULL << 17)
#define SILICO_HWPROBE_EXT_ZVBC              (1ULL << 18)
#define SILICO_HWPROBE_EXT_ZVKB              (1ULL << 19)
#define SILICO_HWPROBE_EXT_ZVKG              (1ULL << 20)
#define SILICO_HWPROBE_EXT_ZVKNED            (1ULL << 21)
#define SILICO_HWPROBE_EXT_ZVKNHA            (1ULL << 22)
#define SILICO_HWPROBE_EXT_ZVKNHB            (1ULL << 23)
#define SILICO_HWPROBE_EXT_ZVKSED            (1ULL << 24)
#define SILICO_HWPROBE_EXT_ZVKSH             (1ULL << 25)
#define SILICO_HWPROBE_EXT_ZVKT              (1ULL << 26)
#define SILICO_HWPROBE_EXT_ZFH               (1ULL << 27)
#define SILICO_HWPROBE_EXT_ZFHMIN            (1ULL << 28)
#define SILICO_HWPROBE_EXT_ZIHINTNTL         (1ULL << 29)
#define SILICO_HWPROBE_EXT_ZVFH              (1ULL << 30)
#define SILICO_HWPROBE_EXT_ZVFHMIN           (1ULL << 31)
#define SILICO_HWPROBE_EXT_ZFA               (1ULL << 32)
#define SILICO_HWPROBE_EXT_ZTSO              (1ULL << 33)
#define SILICO_HWPROBE_EXT_ZACAS             (1ULL << 34)
#define SILICO_HWPROBE_EXT_ZICOND            (1ULL << 35)
#define SILICO_HWPROBE_EXT_ZIHINTPAUSE       (1ULL << 36)
#define SILICO_HWPROBE_EXT_ZVE32X            (1ULL << 37)
#define SILICO_HWPROBE_EXT_ZVE32F            (1ULL << 38)
#define SILICO_HWPROBE_EXT_ZVE64X            (1ULL << 39)
#define SILICO_HWPROBE_EXT_ZVE64F            (1ULL << 40)
#define SILICO_HWPROBE_EXT_ZVE64D            (1ULL << 41)
#define SILICO_HWPROBE_EXT_ZIMOP             (1ULL << 42)
#define SILICO_HWPROBE_EXT_ZCA               (1ULL << 43)
#define SILICO_HWPROBE_EXT_ZCB               (1ULL << 44)
#define SILICO_HWPROBE_EXT_ZCD               (1ULL << 45)
#define SILICO_HWPROBE_EXT_ZCF               (1ULL << 46)
#define SILICO_HWPROBE_EXT_ZCMOP             (1ULL << 47)
#define SILICO_HWPROBE_EXT_ZAWRS             (1ULL << 48)
#define SILICO_HWPROBE_EXT_SUPM              (1ULL << 49)
#define SILICO_HWPROBE_EXT_ZICNTR            (1ULL << 50)
#define SILICO_HWPROBE_EXT_ZIHPM             (1ULL << 51)
#define SILICO_HWPROBE_EXT_ZFBFMIN           (1ULL << 52)
#define SILICO_HWPROBE_EXT_ZVFBFMIN          (1ULL << 53)
#define SILICO_HWPROBE_EXT_ZVFBFWMA          (1ULL << 54)
#define SILICO_HWPROBE_EXT_ZICBOM            (1ULL << 55)
#define SILICO_HWPROBE_EXT_ZAAMO             (1ULL << 56)
#define SILICO_HWPROBE_EXT_ZALRSC            (1ULL << 57)
#define SILICO_HWPROBE_EXT_ZABHA             (1ULL << 58)
#define SILICO_HWPROBE_EXT_ZALASR            (1ULL << 59)
#define SILICO_HWPROBE_EXT_ZICBOP            (1ULL << 60)
#define SILICO_HWPROBE_EXT_ZILSD             (1ULL << 61)
#define SILICO_HWPROBE_EXT_ZCLSD             (1ULL << 62)
#define SILICO_HWPROBE_EXT_ZICFILP           (1ULL << 63)

#define SILICO_HWPROBE_EXT1_ZICFISS          (1ULL << 0)
#define SILICO_HWPROBE_EXT1_ZICCLSM          (1ULL << 1)
#define SILICO_HWPROBE_EXT1_ZICCAMOA         (1ULL << 2)
#define SILICO_HWPROBE_EXT1_ZICCIF           (1ULL << 3)
#define SILICO_HWPROBE_EXT1_ZICCRSE          (1ULL << 4)
#define SILICO_HWPROBE_EXT1_ZA64RS           (1ULL << 5)
#define SILICO_HWPROBE_EXT1_B                (1ULL << 6)
#define SILICO_HWPROBE_EXT1_ZIC64B           (1ULL << 7)

static void probe_linux_riscv_hwprobe(ErlNifEnv *env, ERL_NIF_TERM *root) {
    struct silico_riscv_hwprobe pairs[6];
    pairs[0].key = SILICO_HWPROBE_KEY_MVENDORID;     pairs[0].value = 0;
    pairs[1].key = SILICO_HWPROBE_KEY_MARCHID;       pairs[1].value = 0;
    pairs[2].key = SILICO_HWPROBE_KEY_MIMPID;        pairs[2].value = 0;
    pairs[3].key = SILICO_HWPROBE_KEY_BASE_BEHAVIOR; pairs[3].value = 0;
    pairs[4].key = SILICO_HWPROBE_KEY_IMA_EXT_0;     pairs[4].value = 0;
    pairs[5].key = SILICO_HWPROBE_KEY_IMA_EXT_1;     pairs[5].value = 0;

    long rc = syscall(
        (long)SYS_riscv_hwprobe,
        pairs,
        (size_t)(sizeof(pairs) / sizeof(pairs[0])),
        (size_t)0,
        (void *)NULL,
        (unsigned long)0
    );
    if (rc != 0) {
        return;
    }

    /* Linux returns -1ULL for MVENDORID/MARCHID/MIMPID when online harts disagree. */
    if (pairs[0].key == SILICO_HWPROBE_KEY_MVENDORID &&
        pairs[0].value > 0 && pairs[0].value != UINT64_MAX) {
        map_put(env, root, "riscv_mvendorid", enif_make_uint64(env, pairs[0].value));
    }
    if (pairs[1].key == SILICO_HWPROBE_KEY_MARCHID &&
        pairs[1].value > 0 && pairs[1].value != UINT64_MAX) {
        map_put(env, root, "riscv_marchid", enif_make_uint64(env, pairs[1].value));
    }
    if (pairs[2].key == SILICO_HWPROBE_KEY_MIMPID &&
        pairs[2].value > 0 && pairs[2].value != UINT64_MAX) {
        map_put(env, root, "riscv_mimpid", enif_make_uint64(env, pairs[2].value));
    }

    ERL_NIF_TERM feats = enif_make_list(env, 0);
    int has_any = 0;

    int has_ima_base =
        (pairs[3].key == SILICO_HWPROBE_KEY_BASE_BEHAVIOR &&
         (pairs[3].value & SILICO_HWPROBE_BASE_BEHAVIOR_IMA) != 0);

    if (has_ima_base) {
        feats = enif_make_list_cell(env, make_bin(env, "rvi"), feats);
        feats = enif_make_list_cell(env, make_bin(env, "rvm"), feats);
        feats = enif_make_list_cell(env, make_bin(env, "rva"), feats);
        has_any = 1;
    }

    if (has_ima_base && pairs[4].key == SILICO_HWPROBE_KEY_IMA_EXT_0) {
        map_put(env, root, "riscv_hwprobe_ima_ext_0", enif_make_atom(env, "true"));
        uint64_t ext0 = pairs[4].value;
        if (ext0 & SILICO_HWPROBE_IMA_FD) {
            feats = enif_make_list_cell(env, make_bin(env, "rvf"), feats);
            feats = enif_make_list_cell(env, make_bin(env, "rvd"), feats);
            has_any = 1;
        }
        static const struct {
            uint64_t mask;
            const char *feat;
        } ext0_table[] = {
            {SILICO_HWPROBE_IMA_C,           "rvc"},
            {SILICO_HWPROBE_IMA_V,           "v1_0"},
            {SILICO_HWPROBE_EXT_ZBA,         "zba"},
            {SILICO_HWPROBE_EXT_ZBB,         "zbb"},
            {SILICO_HWPROBE_EXT_ZBS,         "zbs"},
            {SILICO_HWPROBE_EXT_ZICBOZ,      "zicboz"},
            {SILICO_HWPROBE_EXT_ZBC,         "zbc"},
            {SILICO_HWPROBE_EXT_ZBKB,        "zbkb"},
            {SILICO_HWPROBE_EXT_ZBKC,        "zbkc"},
            {SILICO_HWPROBE_EXT_ZBKX,        "zbkx"},
            {SILICO_HWPROBE_EXT_ZKND,        "zknd"},
            {SILICO_HWPROBE_EXT_ZKNE,        "zkne"},
            {SILICO_HWPROBE_EXT_ZKNH,        "zknh"},
            {SILICO_HWPROBE_EXT_ZKSED,       "zksed"},
            {SILICO_HWPROBE_EXT_ZKSH,        "zksh"},
            {SILICO_HWPROBE_EXT_ZKT,         "zkt"},
            {SILICO_HWPROBE_EXT_ZVBB,        "zvbb"},
            {SILICO_HWPROBE_EXT_ZVBC,        "zvbc"},
            {SILICO_HWPROBE_EXT_ZVKB,        "zvkb"},
            {SILICO_HWPROBE_EXT_ZVKG,        "zvkg"},
            {SILICO_HWPROBE_EXT_ZVKNED,      "zvkned"},
            {SILICO_HWPROBE_EXT_ZVKNHA,      "zvknha"},
            {SILICO_HWPROBE_EXT_ZVKNHB,      "zvknhb"},
            {SILICO_HWPROBE_EXT_ZVKSED,      "zvksed"},
            {SILICO_HWPROBE_EXT_ZVKSH,       "zvksh"},
            {SILICO_HWPROBE_EXT_ZVKT,        "zvkt"},
            {SILICO_HWPROBE_EXT_ZFH,         "zfh"},
            {SILICO_HWPROBE_EXT_ZFHMIN,      "zfhmin"},
            {SILICO_HWPROBE_EXT_ZIHINTNTL,   "zihintntl"},
            {SILICO_HWPROBE_EXT_ZVFH,        "zvfh"},
            {SILICO_HWPROBE_EXT_ZVFHMIN,     "zvfhmin"},
            {SILICO_HWPROBE_EXT_ZFA,         "zfa"},
            {SILICO_HWPROBE_EXT_ZTSO,        "ztso"},
            {SILICO_HWPROBE_EXT_ZACAS,       "zacas"},
            {SILICO_HWPROBE_EXT_ZICOND,      "zicond"},
            {SILICO_HWPROBE_EXT_ZIHINTPAUSE, "zihintpause"},
            {SILICO_HWPROBE_EXT_ZVE32X,      "zve32x"},
            {SILICO_HWPROBE_EXT_ZVE32F,      "zve32f"},
            {SILICO_HWPROBE_EXT_ZVE64X,      "zve64x"},
            {SILICO_HWPROBE_EXT_ZVE64F,      "zve64f"},
            {SILICO_HWPROBE_EXT_ZVE64D,      "zve64d"},
            {SILICO_HWPROBE_EXT_ZIMOP,       "zimop"},
            {SILICO_HWPROBE_EXT_ZCA,         "zca"},
            {SILICO_HWPROBE_EXT_ZCB,         "zcb"},
            {SILICO_HWPROBE_EXT_ZCD,         "zcd"},
            {SILICO_HWPROBE_EXT_ZCF,         "zcf"},
            {SILICO_HWPROBE_EXT_ZCMOP,       "zcmop"},
            {SILICO_HWPROBE_EXT_ZAWRS,       "zawrs"},
            {SILICO_HWPROBE_EXT_SUPM,        "supm"},
            {SILICO_HWPROBE_EXT_ZICNTR,      "zicntr"},
            {SILICO_HWPROBE_EXT_ZIHPM,       "zihpm"},
            {SILICO_HWPROBE_EXT_ZFBFMIN,     "zfbfmin"},
            {SILICO_HWPROBE_EXT_ZVFBFMIN,    "zvfbfmin"},
            {SILICO_HWPROBE_EXT_ZVFBFWMA,    "zvfbfwma"},
            {SILICO_HWPROBE_EXT_ZICBOM,      "zicbom"},
            {SILICO_HWPROBE_EXT_ZAAMO,       "zaamo"},
            {SILICO_HWPROBE_EXT_ZALRSC,      "zalrsc"},
            {SILICO_HWPROBE_EXT_ZABHA,       "zabha"},
            {SILICO_HWPROBE_EXT_ZALASR,      "zalasr"},
            {SILICO_HWPROBE_EXT_ZICBOP,      "zicbop"},
            {SILICO_HWPROBE_EXT_ZILSD,       "zilsd"},
            {SILICO_HWPROBE_EXT_ZCLSD,       "zclsd"},
            {SILICO_HWPROBE_EXT_ZICFILP,     "zicfilp"}
        };
        for (size_t i = 0; i < sizeof(ext0_table) / sizeof(ext0_table[0]); i++) {
            if (ext0 & ext0_table[i].mask) {
                feats = enif_make_list_cell(env, make_bin(env, ext0_table[i].feat), feats);
                has_any = 1;
            }
        }
    }

    if (has_ima_base && pairs[5].key == SILICO_HWPROBE_KEY_IMA_EXT_1) {
        uint64_t ext1 = pairs[5].value;
        static const struct {
            uint64_t mask;
            const char *feat;
        } ext1_table[] = {
            {SILICO_HWPROBE_EXT1_ZICFISS,  "zicfiss"},
            {SILICO_HWPROBE_EXT1_ZICCLSM,  "zicclsm"},
            {SILICO_HWPROBE_EXT1_ZICCAMOA, "ziccamoa"},
            {SILICO_HWPROBE_EXT1_ZICCIF,   "ziccif"},
            {SILICO_HWPROBE_EXT1_ZICCRSE,  "ziccrse"},
            {SILICO_HWPROBE_EXT1_ZA64RS,   "za64rs"},
            {SILICO_HWPROBE_EXT1_B,        "rvb"},
            {SILICO_HWPROBE_EXT1_ZIC64B,   "zic64b"}
        };
        for (size_t i = 0; i < sizeof(ext1_table) / sizeof(ext1_table[0]); i++) {
            if (ext1 & ext1_table[i].mask) {
                feats = enif_make_list_cell(env, make_bin(env, ext1_table[i].feat), feats);
                has_any = 1;
            }
        }
    }

    if (has_any) {
        map_put(env, root, "riscv_hwprobe_features", feats);
    }
}

#endif /* __riscv */

static int trim_prop_line(char *buf, size_t n) {
    size_t len = 0;
    while (len < n && buf[len] != '\0' && buf[len] != '\n' && buf[len] != '\r') {
        len++;
    }
    size_t start = 0;
    while (start < len && (buf[start] == ' ' || buf[start] == '\t')) {
        start++;
    }
    while (len > start && (buf[len - 1] == ' ' || buf[len - 1] == '\t')) {
        len--;
    }
    size_t out_len = len - start;
    if (out_len == 0) return 0;
    if (start > 0) memmove(buf, buf + start, out_len);
    buf[out_len] = '\0';
    return 1;
}

#if defined(__ANDROID__)
static int read_android_prop(const char *key, char *buf, size_t cap) {
    if (!key || !buf || cap < 2) return 0;
    char raw[PROP_VALUE_MAX + 1];
    memset(raw, 0, sizeof(raw));
    int n = __system_property_get(key, raw);
    if (n <= 0) return 0;
    size_t copy_len = (size_t)n;
    if (copy_len >= sizeof(raw)) copy_len = sizeof(raw) - 1;
    if (copy_len >= cap) copy_len = cap - 1;
    memcpy(buf, raw, copy_len);
    buf[copy_len] = '\0';
    return trim_prop_line(buf, copy_len);
}
#else
static int read_android_prop(const char *key, char *buf, size_t cap) {
    if (!key || !buf || cap < 2) return 0;
    size_t key_len = strlen(key);
    if (key_len == 0 || key_len >= 64) return 0;

    int pipefd[2];
    if (pipe(pipefd) != 0) return 0;
    (void)fcntl(pipefd[0], F_SETFD, FD_CLOEXEC);
    (void)fcntl(pipefd[1], F_SETFD, FD_CLOEXEC);

    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions) != 0) {
        close(pipefd[0]);
        close(pipefd[1]);
        return 0;
    }

    int rc = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    if (rc == 0) rc = posix_spawn_file_actions_adddup2(&actions, pipefd[1], STDOUT_FILENO);
    if (rc == 0) rc = posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    if (rc == 0) rc = posix_spawn_file_actions_addclose(&actions, pipefd[0]);
    if (rc == 0) rc = posix_spawn_file_actions_addclose(&actions, pipefd[1]);
    if (rc != 0) {
        posix_spawn_file_actions_destroy(&actions);
        close(pipefd[0]);
        close(pipefd[1]);
        return 0;
    }

    char exe_buf[] = "/system/bin/getprop";
    char key_buf[64];
    memcpy(key_buf, key, key_len + 1);
    char *argv[3];
    argv[0] = exe_buf;
    argv[1] = key_buf;
    argv[2] = NULL;
    char *envp[1];
    envp[0] = NULL;

    pid_t pid = 0;
    int spawn_rc = posix_spawn(&pid, exe_buf, &actions, NULL, argv, envp);
    posix_spawn_file_actions_destroy(&actions);
    close(pipefd[1]);
    if (spawn_rc != 0) {
        close(pipefd[0]);
        return 0;
    }

    size_t n = 0;
    size_t discarded = 0;
    size_t max_read = cap - 1;
    for (;;) {
        if (n < max_read) {
            ssize_t r = read(pipefd[0], buf + n, max_read - n);
            if (r < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (r == 0) break;
            n += (size_t)r;
        } else {
            char discard[64];
            ssize_t r = read(pipefd[0], discard, sizeof(discard));
            if (r < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (r == 0) break;
            discarded += (size_t)r;
            if (discarded >= 4096) break;
        }
    }
    close(pipefd[0]);

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) break;
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        return 0;
    }

    buf[n] = '\0';
    return trim_prop_line(buf, n);
}
#endif

static void probe_linux_android_props(ErlNifEnv *env, ERL_NIF_TERM *root) {
#if !defined(__ANDROID__)
    if (access("/system/bin/getprop", X_OK) != 0) {
        return;
    }
#endif
    char val[256];
    if (read_android_prop("ro.product.model", val, sizeof(val))) {
        map_put(env, root, "android_product_model", make_bin(env, val));
    }
    if (read_android_prop("ro.soc.manufacturer", val, sizeof(val))) {
        map_put(env, root, "android_soc_manufacturer", make_bin(env, val));
    }
    if (read_android_prop("ro.soc.model", val, sizeof(val))) {
        map_put(env, root, "android_soc_model", make_bin(env, val));
    }
}

static ERL_NIF_TERM probe_linux(ErlNifEnv *env) {
    ERL_NIF_TERM root = enif_make_new_map(env);
    map_put(env, &root, "os", make_host_os(env));
    map_put(env, &root, "arch", make_host_arch(env));
    map_put(env, &root, "endian", make_host_endian(env));
    map_put(env, &root, "ptr_bits", enif_make_uint64(env, (uint64_t)(sizeof(void *) * 8)));

#if defined(__ANDROID__)
    map_put(env, &root, "libc_abi", make_bin(env, "bionic"));
#elif defined(__GLIBC__) && !defined(__UCLIBC__)
    char abi_buf[64];
    snprintf(abi_buf, sizeof(abi_buf), "gnu%s", gnu_get_libc_version());
    map_put(env, &root, "libc_abi", make_bin(env, abi_buf));
#else
    char *maps = read_file_alloc("/proc/self/maps", 262144);
    if (maps) {
        if (strstr(maps, "ld-musl") || strstr(maps, "libc.musl")) {
            map_put(env, &root, "libc_abi", make_bin(env, "musl"));
        }
        free(maps);
    }
#endif

    long ps = sysconf(_SC_PAGESIZE);
    if (ps > 0) map_put(env, &root, "page_size", enif_make_uint64(env, (uint64_t)ps));

#if defined(_SC_LEVEL1_DCACHE_LINESIZE) && !defined(__riscv)
    /* On RISC-V glibc, sysconf(_SC_LEVEL1_DCACHE_LINESIZE) reads auxv AT_L1D_CACHEGEOMETRY,
       which belongs in auxv_cache_line_size (behind sysfs coherency_line_size) to match
       musl and pure_erlang precedence. */
    long cls = sysconf(_SC_LEVEL1_DCACHE_LINESIZE);
    if (cls > 0) {
        map_put(env, &root, "cache_line_size", enif_make_uint64(env, (uint64_t)cls));
    }
#endif

    size_t cpu_cnt = 0;
    uint32_t max_cpu_id = 0;
    uint32_t *cpu_ids = scan_cpu_ids(&cpu_cnt, &max_cpu_id);
    if (!cpu_ids || cpu_cnt == 0) {
        free(cpu_ids);
        return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_atom(env, "sysfs_unavailable"));
    }

    /* Size sched_getaffinity buffer from possible CPUs and grow on EINVAL (supports >1024 / hotplug CPUs). */
    uint32_t possible_max = max_cpu_id;
    char *possible_str = read_file_alloc("/sys/devices/system/cpu/possible", 262144);
    if (possible_str) {
        uint32_t pm = max_id_in_cpulist(possible_str);
        if (pm > possible_max) possible_max = pm;
        free(possible_str);
    }

    size_t num_bits = (size_t)possible_max + 64u;
    if (num_bits < 1024u) num_bits = 1024u;
    size_t set_size = 0;
    cpu_set_t *aff_set = NULL;
    int have_aff = 0;
    while (num_bits <= 65536u) {
        set_size = CPU_ALLOC_SIZE(num_bits);
        aff_set = CPU_ALLOC(num_bits);
        if (!aff_set) break;
        CPU_ZERO_S(set_size, aff_set);
        if (sched_getaffinity(getpid(), set_size, aff_set) == 0) {
            have_aff = 1;
            break;
        }
        int err = errno;
        CPU_FREE(aff_set);
        aff_set = NULL;
        if (err != EINVAL) break;
        num_bits *= 2u;
    }

    /* Intel hybrid PMU lists if exposed (core / atom / lowpower) */
    char *core_str = read_file_alloc("/sys/devices/cpu_core/cpus", 262144);
    if (core_str) {
        map_put(env, &root, "intel_core_cpu_ids", parse_cpulist_to_erl(env, core_str));
        free(core_str);
    }
    char *atom_str = read_file_alloc("/sys/devices/cpu_atom/cpus", 262144);
    if (atom_str) {
        map_put(env, &root, "intel_atom_cpu_ids", parse_cpulist_to_erl(env, atom_str));
        free(atom_str);
    }
    char *lp_str = read_file_alloc("/sys/devices/cpu_lowpower/cpus", 262144);
    if (lp_str) {
        map_put(env, &root, "intel_lowpower_cpu_ids", parse_cpulist_to_erl(env, lp_str));
        free(lp_str);
    }

    char *online_list_str = read_file_alloc("/sys/devices/system/cpu/online", 262144);

    ERL_NIF_TERM affinity_list = enif_make_list(env, 0);
    ERL_NIF_TERM cpu_entries = enif_make_list(env, 0);

    for (size_t i = cpu_cnt; i > 0; i--) {
        uint32_t cid = cpu_ids[i - 1];
        ERL_NIF_TERM cm = enif_make_new_map(env);
        char path[256];
        char small_buf[128];
        int64_t iv = 0;
        uint64_t uv = 0;

        map_put(env, &cm, "id", enif_make_uint(env, cid));

        int is_online = 1;
        snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%u/online", cid);
        if (read_file_i64(path, &iv)) {
            is_online = (iv != 0);
        } else if (online_list_str && online_list_str[0] != '\0') {
            int found_online = 0;
            const char *op = online_list_str;
            while (*op) {
                while (*op == ' ' || *op == ',' || *op == '\n' || *op == '\r' || *op == '\t') op++;
                if (!isdigit((unsigned char)*op)) break;
                char *end1 = NULL;
                unsigned long a = strtoul(op, &end1, 10);
                unsigned long b = a;
                op = end1;
                if (*op == '-') {
                    op++;
                    char *end2 = NULL;
                    b = strtoul(op, &end2, 10);
                    op = end2;
                }
                if ((unsigned long)cid >= a && (unsigned long)cid <= b) {
                    found_online = 1;
                    break;
                }
                while (*op && *op != ',') op++;
            }
            is_online = found_online;
        }
        map_put(env, &cm, "online", enif_make_atom(env, is_online ? "true" : "false"));

        int is_schedulable = is_online && (have_aff ? ((size_t)cid < num_bits && CPU_ISSET_S(cid, set_size, aff_set) != 0) : 1);
        map_put(env, &cm, "schedulable", enif_make_atom(env, is_schedulable ? "true" : "false"));
        if (is_schedulable) {
            affinity_list = enif_make_list_cell(env, enif_make_uint(env, cid), affinity_list);
        }

        snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%u/topology/physical_package_id", cid);
        if (read_file_i64(path, &iv) && iv >= 0 && iv != 0xffff && iv != 0xffffffffLL)
            map_put(env, &cm, "package_id", enif_make_int64(env, iv));

        snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%u/topology/die_id", cid);
        if (read_file_i64(path, &iv) && iv >= 0 && iv != 0xffff && iv != 0xffffffffLL)
            map_put(env, &cm, "die_id", enif_make_int64(env, iv));

        snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%u/topology/cluster_id", cid);
        if (read_file_i64(path, &iv) && iv >= 0 && iv != 0xffff && iv != 0xffffffffLL)
            map_put(env, &cm, "cluster_id", enif_make_int64(env, iv));

        snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%u/topology/core_id", cid);
        if (read_file_i64(path, &iv) && iv >= 0 && iv != 0xffff && iv != 0xffffffffLL)
            map_put(env, &cm, "core_id", enif_make_int64(env, iv));

        snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%u/topology/core_cpus_list", cid);
        char *sib_str = read_file_alloc(path, 262144);
        if (!sib_str) {
            snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%u/topology/thread_siblings_list", cid);
            sib_str = read_file_alloc(path, 262144);
        }
        if (sib_str) {
            map_put(env, &cm, "thread_siblings", parse_cpulist_to_erl(env, sib_str));
            free(sib_str);
        }

        snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%u/cpu_capacity", cid);
        if (read_file_u64(path, &uv) && uv > 0) map_put(env, &cm, "capacity", enif_make_uint64(env, uv));

        snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%u/cpufreq/cpuinfo_min_freq", cid);
        if (read_file_u64(path, &uv) && uv > 0) map_put(env, &cm, "min_freq_khz", enif_make_uint64(env, uv));

        snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%u/cpufreq/cpuinfo_max_freq", cid);
        if (read_file_u64(path, &uv) && uv > 0) map_put(env, &cm, "max_freq_khz", enif_make_uint64(env, uv));

        snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%u/cpufreq/related_cpus", cid);
        char *rel_str = read_file_alloc(path, 262144);
        if (rel_str) {
            for (char *q = rel_str; *q; q++) {
                if (*q == ' ') *q = ',';
            }
            map_put(env, &cm, "related_cpus", parse_cpulist_to_erl(env, rel_str));
            free(rel_str);
        }

        snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%u/cpufreq/amd_pstate_highest_perf", cid);
        if (read_file_u64(path, &uv) && uv > 0) map_put(env, &cm, "cppc_highest_perf", enif_make_uint64(env, uv));

        snprintf(path, sizeof(path), "/sys/devices/system/cpu/cpu%u/regs/identification/midr_el1", cid);
        if (read_file_u64(path, &uv) && uv > 0) map_put(env, &cm, "midr", enif_make_uint64(env, uv));

        /* Cache entries per CPU */
        ERL_NIF_TERM c_list = enif_make_list(env, 0);
        for (int idx = 7; idx >= 0; idx--) {
            char cdir[256];
            snprintf(cdir, sizeof(cdir), "/sys/devices/system/cpu/cpu%u/cache/index%d", cid, idx);
            char lvl_path[280];
            snprintf(lvl_path, sizeof(lvl_path), "%s/level", cdir);
            if (!read_file_u64(lvl_path, &uv) || uv == 0) continue;

            ERL_NIF_TERM cinfo = enif_make_new_map(env);
            map_put(env, &cinfo, "level", enif_make_uint64(env, uv));

            snprintf(lvl_path, sizeof(lvl_path), "%s/type", cdir);
            if (read_file_str(lvl_path, small_buf, sizeof(small_buf))) {
                map_put(env, &cinfo, "type", make_bin(env, small_buf));
            }
            snprintf(lvl_path, sizeof(lvl_path), "%s/size", cdir);
            if (read_file_str(lvl_path, small_buf, sizeof(small_buf))) {
                map_put(env, &cinfo, "size_str", make_bin(env, small_buf));
            }
            snprintf(lvl_path, sizeof(lvl_path), "%s/coherency_line_size", cdir);
            if (read_file_u64(lvl_path, &uv) && uv > 0) {
                map_put(env, &cinfo, "line_size_bytes", enif_make_uint64(env, uv));
            }
            snprintf(lvl_path, sizeof(lvl_path), "%s/shared_cpu_list", cdir);
            char *sh_str = read_file_alloc(lvl_path, 262144);
            if (sh_str) {
                map_put(env, &cinfo, "shared_cpu_ids", parse_cpulist_to_erl(env, sh_str));
                free(sh_str);
            }
            c_list = enif_make_list_cell(env, cinfo, c_list);
        }
        map_put(env, &cm, "caches", c_list);

        cpu_entries = enif_make_list_cell(env, cm, cpu_entries);
    }

    if (online_list_str) free(online_list_str);
    if (aff_set) CPU_FREE(aff_set);
    free(cpu_ids);

    map_put(env, &root, "linux_cpus", cpu_entries);
    map_put(env, &root, "affinity_cpu_ids", affinity_list);
    map_put(env, &root, "numa_nodes", probe_linux_numa(env));
    probe_linux_cgroup(env, &root);
    map_put(env, &root, "proc_cpuinfo", read_proc_cpuinfo(env));
    {
        char dt_model[256];
        if (read_file_dt_str("/proc/device-tree/model", dt_model, sizeof(dt_model))) {
            map_put(env, &root, "dt_model", make_bin(env, dt_model));
        }
    }
    probe_linux_android_props(env, &root);

    /* Arch-specific kernel hardware capabilities */
#if defined(__aarch64__)
    unsigned long hwcap = getauxval(AT_HWCAP);
    unsigned long hwcap2 = getauxval(AT_HWCAP2);
    map_put(env, &root, "linux_hwcap", enif_make_uint64(env, (uint64_t)hwcap));
    map_put(env, &root, "linux_hwcap2", enif_make_uint64(env, (uint64_t)hwcap2));

    {
        uint64_t cntfrq = read_arm64_cntfrq_hz();
        if (cntfrq > 0) {
            map_put(env, &root, "cntfrq_hz", enif_make_uint64(env, cntfrq));
        }
    }

    /* SVE vector width (prctl PR_SVE_GET_VL = 51) vs SME streaming width (PR_SME_GET_VL = 64).
       Do not fabricate vlen_bits = 128 when HWCAP_SVE is set and prctl fails (matches pure_erlang). */
#ifndef PR_SVE_GET_VL
#define PR_SVE_GET_VL 51
#endif
#ifndef PR_SME_GET_VL
#define PR_SME_GET_VL 64
#endif
    if (hwcap & (1UL << 22)) { /* HWCAP_SVE */
        int vl = prctl(PR_SVE_GET_VL, 0, 0, 0, 0);
        if (vl > 0) {
            uint64_t bytes = (uint64_t)(vl & 0xffff);
            if (bytes >= 16) {
                map_put(env, &root, "vlen_bits", enif_make_uint64(env, bytes * 8));
            }
        }
    } else {
        map_put(env, &root, "vlen_bits", enif_make_uint64(env, 128));
    }

    if (hwcap2 & (1UL << 23)) { /* HWCAP2_SME */
        int svl = prctl(PR_SME_GET_VL, 0, 0, 0, 0);
        if (svl > 0) {
            uint64_t bytes = (uint64_t)(svl & 0xffff);
            if (bytes >= 16) {
                map_put(env, &root, "sme_svl_bits", enif_make_uint64(env, bytes * 8));
            }
        }
    }
#elif defined(__x86_64__)
    ERL_NIF_TERM x_vendor = enif_make_atom(env, "undefined");
    ERL_NIF_TERM x_brand = enif_make_atom(env, "undefined");
    ERL_NIF_TERM x_feats = enif_make_list(env, 0);
    uint64_t x_vlen = 128;
    probe_x86_cpuid(env, 0, &x_vendor, &x_brand, &x_feats, &x_vlen);
    if (!enif_is_atom(env, x_vendor)) map_put(env, &root, "vendor", x_vendor);
    if (!enif_is_atom(env, x_brand)) map_put(env, &root, "brand", x_brand);
    map_put(env, &root, "isa_features", x_feats);
    map_put(env, &root, "vlen_bits", enif_make_uint64(env, x_vlen));
#elif defined(__riscv)
    unsigned long hwcap = getauxval(AT_HWCAP);
    map_put(env, &root, "linux_hwcap", enif_make_uint64(env, (uint64_t)hwcap));

    {
        unsigned long line = getauxval(AT_L1D_CACHEGEOMETRY) & 0xffffUL;
        if (line == 0) line = getauxval(AT_L1I_CACHEGEOMETRY) & 0xffffUL;
        if (line == 0) line = getauxval(AT_L2_CACHEGEOMETRY) & 0xffffUL;
        if (line > 0) {
            map_put(env, &root, "auxv_cache_line_size", enif_make_uint64(env, (uint64_t)line));
        }
    }
    {
        unsigned long l1i_sz = getauxval(AT_L1I_CACHESIZE);
        unsigned long l1d_sz = getauxval(AT_L1D_CACHESIZE);
        unsigned long l2_sz  = getauxval(AT_L2_CACHESIZE);
        if (l1i_sz > 0) map_put(env, &root, "l1i_bytes", enif_make_uint64(env, (uint64_t)l1i_sz));
        if (l1d_sz > 0) map_put(env, &root, "l1d_bytes", enif_make_uint64(env, (uint64_t)l1d_sz));
        if (l2_sz > 0)  map_put(env, &root, "l2_bytes",  enif_make_uint64(env, (uint64_t)l2_sz));
    }

    /* Query SYS_riscv_hwprobe as a /proc-independent fallback for IDs and ISA bits.
       Do not query thread-local prctl(PR_RISCV_V_GET_CONTROL) here because probe_raw/0
       runs on a dirty I/O scheduler thread while silico_cpu caches snapshots VM-wide;
       process-wide RVV gating uses AT_HWCAP bit 21 (COMPAT_HWCAP_ISA_V) identically
       across NIF and pure_erlang. Do not execute csrr vlenb here either: Linux does
       not expose vlenb via procfs/sysfs and csrr vlenb traps with SIGILL when RVV is
       disabled. */
    probe_linux_riscv_hwprobe(env, &root);
#endif

    return enif_make_tuple2(env, enif_make_atom(env, "ok"), root);
}

#endif /* __linux__ */

/* ---------------- NIF Entrypoints ---------------- */

static ERL_NIF_TERM nif_is_loaded(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    (void)argv;
    return enif_make_atom(env, "true");
}

static ERL_NIF_TERM nif_probe_raw(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argv;
    if (argc != 0) return enif_make_badarg(env);
#if defined(__APPLE__)
    return probe_macos(env);
#elif defined(__linux__)
    return probe_linux(env);
#else
    return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_atom(env, "unsupported_os"));
#endif
}

static int on_load(ErlNifEnv *env, void **priv_data, ERL_NIF_TERM load_info) {
    (void)env;
    (void)priv_data;
    (void)load_info;
    return 0;
}

static int on_upgrade(ErlNifEnv *env, void **priv_data, void **old_priv_data, ERL_NIF_TERM load_info) {
    (void)env;
    (void)priv_data;
    (void)old_priv_data;
    (void)load_info;
    return 0;
}

static ErlNifFunc nif_funcs[] = {
    {"is_loaded", 0, nif_is_loaded, 0},
    {"probe_raw", 0, nif_probe_raw, ERL_NIF_DIRTY_JOB_IO_BOUND}
};

ERL_NIF_INIT(silico_cpu_nif, nif_funcs, on_load, NULL, on_upgrade, NULL)
