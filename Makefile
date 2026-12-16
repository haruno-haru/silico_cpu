# Environment variables (optional):
#   PRIV_DIR               output directory (defaults to ./priv)
#   ERTS_INCLUDE_DIR       override Erlang ERTS include path
#   ERL_CFLAGS             optional Erlang include flags (e.g. Nerves/Buildroot)
#   NERVES_SDK_SYSROOT     Nerves target sysroot path
#   CROSSCOMPILE           cross-compiler prefix (e.g. Nerves or aarch64-linux-gnu-)
#   SILICO_CPU_NO_NIF      1/true/yes skips C build; 0/false/no forces it
#   SILICO_CPU_PURE_ERLANG fallback pure-Erlang toggle

PRIV_DIR ?= $(CURDIR)/priv
NIF_SO = $(PRIV_DIR)/silico_cpu_nif.so
SRC = c_src/silico_cpu_nif.c

.DEFAULT_GOAL := all

NO_NIF_FLAG := $(shell printf '%s' "$(SILICO_CPU_NO_NIF)" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
PURE_FLAG := $(shell printf '%s' "$(SILICO_CPU_PURE_ERLANG)" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')
BUILD_TARGETS := $(shell printf '%s %s' "$(MIX_TARGET)" "$(REBAR_TARGET)" | tr '[:upper:]' '[:lower:]')

SKIP_NIF :=
ifneq ($(filter 1 true yes,$(NO_NIF_FLAG)),)
  SKIP_NIF := 1
else ifneq ($(filter 0 false no,$(NO_NIF_FLAG)),)
  SKIP_NIF :=
else ifneq ($(filter 1 true yes,$(PURE_FLAG)),)
  SKIP_NIF := 1
else ifneq ($(filter 0 false no,$(PURE_FLAG)),)
  SKIP_NIF :=
else ifneq ($(findstring wasm,$(BUILD_TARGETS)),)
  SKIP_NIF := 1
endif

.PHONY: all clean

ifdef SKIP_NIF
all:
	@ rm -f "$(NIF_SO)"
	@ echo "[silico_cpu] pure-Erlang mode enabled; skipping NIF build"
else
CROSS_PREFIX := $(strip $(CROSSCOMPILE))
NEED_CROSS_CC :=
ifeq ($(origin CC),default)
  NEED_CROSS_CC := 1
else ifeq ($(strip $(CC)),)
  NEED_CROSS_CC := 1
endif
ifneq ($(CROSS_PREFIX),)
  ifdef NEED_CROSS_CC
    ifneq ($(filter %-,$(CROSS_PREFIX)),)
      CC := $(CROSS_PREFIX)gcc
    else
      CC := $(CROSS_PREFIX)-gcc
    endif
  endif
endif

# Detect target OS and architecture from the active compiler triple first so cross-compilers
# (Nerves, Buildroot, zig cc, etc.) never inherit the build host's uname -s / uname -m.
TARGET_TRIPLE := $(shell $(CC) -dumpmachine 2>/dev/null | tr '[:upper:]' '[:lower:]')

ifneq ($(findstring darwin,$(TARGET_TRIPLE)),)
  TARGET_OS := Darwin
else ifneq ($(findstring linux,$(TARGET_TRIPLE)),)
  TARGET_OS := Linux
else ifneq ($(CROSS_PREFIX),)
  TARGET_OS := Linux
else
  TARGET_OS := $(shell uname -s)
endif

ifneq ($(strip $(TARGET_TRIPLE)),)
  TARGET_ARCH := $(TARGET_TRIPLE)
else
  TARGET_ARCH := $(shell uname -m | tr '[:upper:]' '[:lower:]')
endif

# Resolve ERTS headers: prefer explicit ERTS_INCLUDE_DIR, then Nerves/Buildroot ERL_CFLAGS
# or NERVES_SDK_SYSROOT, then ERLANG_ROOT_DIR/ERLANG_ERTS_VER, and finally host erl.
ERTS_CFLAGS :=
ifneq ($(strip $(ERTS_INCLUDE_DIR)),)
  ERTS_CFLAGS := -I"$(ERTS_INCLUDE_DIR)"
else ifneq ($(strip $(ERL_CFLAGS)),)
  ERTS_CFLAGS := $(ERL_CFLAGS)
else ifneq ($(strip $(NERVES_SDK_SYSROOT)),)
  NERVES_ERTS_INC := $(shell ls -d "$(NERVES_SDK_SYSROOT)"/usr/lib/erlang/erts-*/include 2>/dev/null | head -n 1)
  ifneq ($(strip $(NERVES_ERTS_INC)),)
    ERTS_CFLAGS := -I"$(NERVES_ERTS_INC)"
  endif
else ifneq ($(and $(strip $(ERLANG_ROOT_DIR)),$(strip $(ERLANG_ERTS_VER))),)
  ERTS_CFLAGS := -I"$(ERLANG_ROOT_DIR)/erts-$(ERLANG_ERTS_VER)/include"
endif
ifeq ($(strip $(ERTS_CFLAGS)),)
  ERTS_INCLUDE_DIR = $(shell erl -noshell -eval 'io:format("~ts/erts-~ts/include", [code:root_dir(), erlang:system_info(version)]), halt().')
  ERTS_CFLAGS = -I"$(ERTS_INCLUDE_DIR)"
endif

NIF_CFLAGS = -fPIC -std=gnu11 -Wall -Wextra -Wno-unused-parameter $(ERTS_CFLAGS)

ifdef DEBUG
  NIF_CFLAGS += -g
else
  NIF_CFLAGS += -O3
endif

ifeq ($(TARGET_OS),Darwin)
  NIF_LDFLAGS = -dynamiclib -undefined dynamic_lookup
  NIF_LDLIBS = -framework IOKit -framework CoreFoundation
else
  NIF_LDFLAGS = -shared
  ifeq ($(TARGET_OS),Linux)
    # Align ELF PT_LOAD segments to 64 KiB on 64-bit Linux targets so binaries run across
    # 4 KiB, 16 KiB, and 64 KiB page-size kernels.
    ifneq ($(or $(findstring aarch64,$(TARGET_ARCH)),$(findstring arm64,$(TARGET_ARCH)),$(findstring x86_64,$(TARGET_ARCH)),$(findstring amd64,$(TARGET_ARCH)),$(findstring riscv64,$(TARGET_ARCH)),$(findstring ppc64,$(TARGET_ARCH)),$(findstring loongarch64,$(TARGET_ARCH))),)
      NIF_LDFLAGS += -Wl,-z,max-page-size=65536
    endif
  endif
  NIF_LDLIBS =
endif

all: $(NIF_SO)

$(NIF_SO): $(SRC) Makefile
	@ mkdir -p "$(PRIV_DIR)"
	$(CC) $(CPPFLAGS) $(NIF_CFLAGS) $(CFLAGS) $(NIF_LDFLAGS) $(LDFLAGS) -o "$(NIF_SO)" "$(SRC)" $(NIF_LDLIBS) $(LDLIBS)
endif

clean:
	rm -f "$(NIF_SO)"
