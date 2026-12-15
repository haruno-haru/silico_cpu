# Environment variables (optional):
#   PRIV_DIR               output directory (defaults to ./priv)
#   ERTS_INCLUDE_DIR       override Erlang ERTS include path
#   CROSSCOMPILE           set for cross-compilation (e.g. Nerves)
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
ifeq ($(CROSSCOMPILE),)
  UNAME_S := $(shell uname -s)
  UNAME_M := $(shell uname -m)
else
  UNAME_S := Linux
  UNAME_M := $(shell $(CC) -dumpmachine 2>/dev/null || uname -m)
endif

ifeq ($(strip $(ERTS_INCLUDE_DIR)),)
  ifneq ($(and $(strip $(ERLANG_ROOT_DIR)),$(strip $(ERLANG_ERTS_VER))),)
    ERTS_INCLUDE_DIR := $(ERLANG_ROOT_DIR)/erts-$(ERLANG_ERTS_VER)/include
  else
    ERTS_INCLUDE_DIR = $(shell erl -noshell -eval 'io:format("~ts/erts-~ts/include", [code:root_dir(), erlang:system_info(version)]), halt().')
  endif
endif

NIF_CFLAGS = -fPIC -std=gnu11 -Wall -Wextra -Wno-unused-parameter -I"$(ERTS_INCLUDE_DIR)"

ifdef DEBUG
  NIF_CFLAGS += -g
else
  NIF_CFLAGS += -O3
endif

ifeq ($(UNAME_S),Darwin)
  NIF_LDFLAGS = -dynamiclib -undefined dynamic_lookup
  NIF_LDLIBS = -framework IOKit -framework CoreFoundation
else
  NIF_LDFLAGS = -shared
  ifneq ($(or $(findstring aarch64,$(UNAME_M)),$(findstring arm64,$(UNAME_M))),)
    NIF_LDFLAGS += -Wl,-z,max-page-size=65536
  endif
  NIF_LDLIBS =
endif

all: $(NIF_SO)

$(NIF_SO): $(SRC) Makefile
	@ mkdir -p "$(PRIV_DIR)"
	$(CC) $(NIF_CFLAGS) $(CFLAGS) $(NIF_LDFLAGS) $(LDFLAGS) -o "$(NIF_SO)" "$(SRC)" $(NIF_LDLIBS) $(LDLIBS)
endif

clean:
	rm -f "$(NIF_SO)"
