# Copyright (c) 2026 Status Research & Development GmbH. Licensed under
# either of:
# - Apache License, version 2.0
# - MIT license
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

JEMALLOC_VERSION := 5.4.0-0-g7a34f18502e7b222724097cdcd499b437d189acc
JEMALLOC_HOST := $(shell $(CC) -dumpmachine)
JEMALLOC_ARCH := $(firstword $(subst -, ,$(JEMALLOC_HOST)))
JEMALLOC_BUILD := build/jemalloc/$(JEMALLOC_HOST)

JEMALLOC_CONFIGURE_FLAGS := \
	--with-version=$(JEMALLOC_VERSION) \
	--disable-cxx \
	--enable-doc=no \
	--enable-shared=no \
	--disable-stats \
	--with-lg-hugepage=21 \
	--with-lg-vaddr=48 \
	--with-malloc-conf=background_thread:true,dirty_decay_ms:30000,muzzy_decay_ms:30000
ifneq ($(JEMALLOC_ARCH),$(shell uname -m))
JEMALLOC_CONFIGURE_FLAGS += --host=$(JEMALLOC_HOST)
endif
ifeq ($(JEMALLOC_ARCH),aarch64)
JEMALLOC_CONFIGURE_FLAGS += --with-lg-page=16
endif

JEMALLOC_SRCS := $(shell find vendor/jemalloc -name .git -prune -o -type f -print)

$(JEMALLOC_BUILD)/lib/libjemalloc_pic.a: $(JEMALLOC_SRCS) jemalloc/configure jemalloc/jemalloc.mk
	rm -rf $(JEMALLOC_BUILD)
	mkdir -p $(JEMALLOC_BUILD)
	cd $(JEMALLOC_BUILD) && CC="$(CC)" CFLAGS=-g0 sh $(CURDIR)/jemalloc/configure --srcdir=$(CURDIR)/vendor/jemalloc $(JEMALLOC_CONFIGURE_FLAGS)
	+ $(MAKE) -C $(JEMALLOC_BUILD) ARFLAGS=crs lib/libjemalloc_pic.a
