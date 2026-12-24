# Copyright (c) 2018-2026 Status Research & Development GmbH. Licensed under
# either of:
# - Apache License, version 2.0
# - MIT license
# at your option. This file may not be copied, modified, or distributed except
# according to those terms.

SHELL := bash # the shell used internally by "make"

# used inside the included makefiles
BUILD_SYSTEM_DIR := vendor/nimbus-build-system

EXCLUDED_NIM_PACKAGES := $(wildcard vendor/nimbus-eth2/vendor/*)

# we don't want an error here, so we can handle things later, in the ".DEFAULT" target
-include $(BUILD_SYSTEM_DIR)/makefiles/variables.mk

# debugging tools + testing tools
TOOLS := \
	nrpc \
	nimbus_history_exporter \
	test_tools_build
TOOLS_DIRS := \
	nrpc \
	tools/nimbus_history_exporter \
	tests
# comma-separated values for the "clean" target
TOOLS_CSV := $(subst $(SPACE),$(COMMA),$(TOOLS))

# Portal debugging tools + testing tools
PORTAL_TOOLS := \
	nimbus_portal_bridge \
	eth_data_exporter \
	portalcli \
	fcli_db
PORTAL_TOOLS_DIRS := \
	portal/bridge \
	portal/bridge/common \
	portal/bridge/beacon \
	portal/bridge/history \
	portal/tools
# comma-separated values for the "clean" target
PORTAL_TOOLS_CSV := $(subst $(SPACE),$(COMMA),$(PORTAL_TOOLS))

# Namespaced variables to avoid conflicts with other makefiles
OS_PLATFORM = $(shell $(CC) -dumpmachine)

VERIF_PROXY_OUT_PATH ?= build/libverifproxy/
ifneq (, $(findstring darwin, $(OS_PLATFORM)))
  VERIFPROXY_LDFLAGS = -lc++ -framework Security
else ifneq (, $(findstring windows, $(OS_PLATFORM)))
  VERIFPROXY_LDFLAGS = -lc++ -lbcrypt -lpthread -lws2_32
else
  VERIFPROXY_LDFLAGS = -lstdc++ -lm
endif

.PHONY: \
	all \
	$(TOOLS) \
	$(FLUFFY_TOOLS) \
	deps \
	update \
	nimbus \
	nimbus_execution_client \
	nimbus_portal_client \
	fluffy \
	nimbus_verified_proxy \
	nimbus_verified_proxy_test \
	libverifproxy \
	libverifproxy_test \
	nimbus_verified_proxy_go_test \
	nimbus_verified_proxy_wasm \
	nimbus_verified_proxy_wasm_debug \
	nimbus_verified_proxy_wasm_test \
	external_sync \
	test \
	test-reproducibility \
	clean \
	libnimbus.so \
	libnimbus.a \
	libbacktrace \
	rocksdb \
	jemalloc \
	dist-linux-amd64 \
	dist-linux-arm64 \
	dist-windows-amd64 \
	dist-macos-arm64 \
	dist \
	eest \
	eest_engine \
	eest_engine_build \
	eest_engine_test \
	eest_blockchain \
	eest_blockchain_build \
	eest_blockchain_test \
	eest_stateless_execution_build \
	eest_stateless_execution_test \
	eest_txpool \
	eest_txpool_build \
	eest_txpool_test \
	eest_full_build \
	eest_full_test \
	eest_tool_build \
	eest_tool_test \
	eest_benchmark_fixtures \
	eest_benchmark_build \
	eest_benchmark_test \
	eest_benchmark_engine_build \
	eest_benchmark_engine_test \
	eest_zkevm_benchmark_fixtures \
	eest_zkevm_benchmark_build \
	eest_zkevm_benchmark_test \
	t8n \
	t8n_test \
	evmstate \
	evmstate_test \
	test_runner \
	test_runner_test \
	stateless_guest_baremetal \
	stateless_guest_native \
	stateless_execution_test

ifeq ($(NIM_PARAMS),)
# "variables.mk" was not included, so we update the submodules.
# selectively download nimbus-eth2 submodules because we don't need all of it's modules
# also hoodi already exceeds github LFS quota

GIT_SUBMODULE_CONFIG := -c lfs.fetchexclude=/public-keys/all.txt,/metadata/genesis.ssz,parsedConsensusGenesis.json -c submodule.fetchJobs=16
GIT_ETH2_SUBMODULES := sepolia hoodi gnosis-chain-configs nim-kzg4844 mainnet glamsterdam-devnets

# TODO this careful setup is destroyed by the update-common target which inits nimbus-eth2 recursively anyway
GIT_SUBMODULE_UPDATE := git $(GIT_SUBMODULE_CONFIG) -c submodule."vendor/nimbus-eth2".update=none submodule update --init --recursive; \
  git $(GIT_SUBMODULE_CONFIG) submodule update vendor/nimbus-eth2; \
  git $(GIT_SUBMODULE_CONFIG) -C vendor/nimbus-eth2/vendor submodule update --init --recursive $(GIT_ETH2_SUBMODULES)

.DEFAULT:
	+@ echo -e "Git submodules not found. Running '$(GIT_SUBMODULE_UPDATE)'.\n"; \
		$(GIT_SUBMODULE_UPDATE); \
		echo
# Now that the included *.mk files appeared, and are newer than this file, Make will restart itself:
# https://www.gnu.org/software/make/manual/make.html#Remaking-Makefiles
#
# After restarting, it will execute its original goal, so we don't have to start a child Make here
# with "$(MAKE) $(MAKECMDGOALS)". Isn't hidden control flow great?

else # "variables.mk" was included. Business as usual until the end of this file.

# default target, because it's the first one that doesn't start with '.'
all: | $(TOOLS) nimbus nimbus_execution_client

# must be included after the default target
-include $(BUILD_SYSTEM_DIR)/makefiles/targets.mk

# "-d:release" cannot be added to config.nims

NIM_PARAMS += -d:release
ifneq ($(if $(ENABLE_LINE_NUMBERS),$(ENABLE_LINE_NUMBERS),0),0)
NIM_PARAMS += -d:chronicles_line_numbers:1
endif

ifeq ($(DISABLE_MARCH_NATIVE),1)
NIM_PARAMS += -d:disableMarchNative
endif

ifeq ($(BOEHM_GC),1)
NIM_PARAMS += --mm:boehm
endif

ifneq (, $(findstring linux, $(OS_PLATFORM)))
ifneq (, $(filter x86_64 aarch64, $(firstword $(subst -, ,$(OS_PLATFORM)))))
USE_JEMALLOC ?= 1
endif
endif

ifeq ($(USE_JEMALLOC),1)
JEMALLOC_USERS := nimbus nimbus_execution_client test test-evm \
	eest_engine eest_blockchain eest_txpool \
	eest_engine_build eest_blockchain_build eest_txpool_build eest_stateless_execution_build \
	eest_benchmark_build eest_benchmark_engine_build eest_zkevm_benchmark_build eest_full_build eest_tool_build
$(JEMALLOC_USERS): private NIM_PARAMS += -d:use_jemalloc --passL:$(CURDIR)/build/jemalloc/$(OS_PLATFORM)/lib/libjemalloc_pic.a --passL:-Wl,-u,malloc
$(JEMALLOC_USERS): | jemalloc
endif

T8N_PARAMS := -d:chronicles_default_output_device=stderr -d:use_system_rocksdb

ifeq ($(USE_LIBBACKTRACE), 0)
  NIM_PARAMS += -d:disable_libbacktrace
endif

# Used in docker/dist/entry_point.sh
# To avoid confusion with USE_SYSTEM_ROCKSDB
ifeq ($(USE_CACHED_ROCKSDB), 1)
  USE_SYSTEM_ROCKSDB = 1
endif

BUILD_END_MSG := "\\x1B[92mBuild completed successfully:\\x1B[39m"

deps: | deps-common nat-libs nimbus.nims build/generate_makefile

# Build the generate_makefile tool which turns Nim compilation into a
# two-step process (nim c --compileOnly → generate_makefile → sub-make)
build/generate_makefile: tools/generate_makefile.nim vendor/nimbus-eth2/tools/generate_makefile.nim | deps-common
	+ echo -e $(BUILD_MSG) "$@" && \
		$(ENV_SCRIPT) $(NIMC) c -o:$@ $(NIM_PARAMS) tools/generate_makefile.nim && \
		echo -e $(BUILD_END_MSG) "$@"

# eth protocol settings, rules from "execution_chain/sync/protocol/eth/variables.mk"
NIM_PARAMS := $(NIM_PARAMS) $(NIM_ETH_PARAMS)

#- deletes and recreates "nimbus.nims" which on Windows is a copy instead of a proper symlink
update: | update-common
	rm -f build/generate_makefile
	rm -fr nimcache/
	rm -rf nimbus.nims && \
		$(MAKE) nimbus.nims $(HANDLE_OUTPUT)

init: | sanity-checks update-test
	rm -rf nimbus.nims && \
		$(MAKE) nimbus.nims $(HANDLE_OUTPUT)
	+ "$(MAKE)" --no-print-directory deps-common

# builds the tools, wherever they are
$(TOOLS): | build deps rocksdb
	+ for D in $(TOOLS_DIRS); do [ -e "$${D}/$@.nim" ] && TOOL_DIR="$${D}" && break; done && \
		echo -e $(BUILD_MSG) "build/$@" && \
		MAKE="$(MAKE)" V="$(V)" $(ENV_SCRIPT) vendor/nimbus-eth2/scripts/compile_nim_program.sh \
		$@ "$${TOOL_DIR}/$@.nim" $(NIM_PARAMS) -d:chronicles_log_level=TRACE && \
		echo -e $(BUILD_END_MSG) "build/$@"

tools: | $(TOOLS)

nimbus nimbus_execution_client: | build deps rocksdb
	+ echo -e $(BUILD_MSG) "build/$@" && \
		MAKE="$(MAKE)" V="$(V)" $(ENV_SCRIPT) vendor/nimbus-eth2/scripts/compile_nim_program.sh \
		$@ "execution_chain/$@.nim" $(NIM_PARAMS) -d:chronicles_log_level=TRACE && \
		echo -e $(BUILD_END_MSG) "build/$@"

check_revision: nimbus_execution_client
	scripts/check_revision.sh


# symlink
nimbus.nims:
	ln -s nimbus.nimble $@

# nim-rocksdb
ROCKSDB_CI_CACHE := build/rocksdb

rocksdb:
ifneq ($(USE_SYSTEM_ROCKSDB), 1)
	+ MAKE="$(MAKE)" \
		scripts/rocksdb_ci_cache.sh $(ROCKSDB_CI_CACHE)
else
ifeq ($(USE_CACHED_ROCKSDB), 1)
	@echo "Using cached RocksDB"
else
	@echo "Using system RocksDB"
endif
endif

jemalloc:
	+ $(MAKE) --no-print-directory -f jemalloc/jemalloc.mk CC="$(CC)" $(HANDLE_OUTPUT)

eest:
	scripts/eest_ci_cache.sh

eest_benchmark_fixtures:
	scripts/eest_ci_cache.sh benchmark benchmark_amsterdam

eest_zkevm_benchmark_fixtures:
	scripts/eest_ci_cache.sh zkevm_benchmark

# builds and runs the nimbus test suite
test: | build deps rocksdb eest
	$(ENV_SCRIPT) $(NIMC) test $(NIM_PARAMS) nimbus.nims

test_import: nimbus_execution_client
	$(ENV_SCRIPT) $(NIMC) test_import $(NIM_PARAMS) nimbus.nims

# builds and runs an EVM-related subset of the nimbus test suite
test-evm: | build deps rocksdb
	$(ENV_SCRIPT) $(NIMC) test_evm $(NIM_PARAMS) nimbus.nims

build_fuzzers:
	$(ENV_SCRIPT) $(NIMC) build_fuzzers $(NIM_PARAMS) nimbus.nims

# Primitive reproducibility test.
#
# On some platforms, with some GCC versions, it may not be possible to get a
# deterministic order for debugging info sections - even with
# "-frandom-seed=...". Striping the binaries should make them identical, though.
test-reproducibility:
	+ [ -e build/nimbus_execution_client ] || $(MAKE) V=0 nimbus_execution_client; \
		MD5SUM1=$$($(MD5SUM) build/nimbus_execution_client | cut -d ' ' -f 1) && \
		rm -rf nimcache/*/nimbus_execution_client && \
		$(MAKE) V=0 nimbus_execution_client && \
		MD5SUM2=$$($(MD5SUM) build/nimbus_execution_client | cut -d ' ' -f 1) && \
		[ "$$MD5SUM1" = "$$MD5SUM2" ] && echo -e "\e[92mSuccess: identical binaries.\e[39m" || \
			{ echo -e "\e[91mFailure: the binary changed between builds.\e[39m"; exit 1; }

# Portal related targets

nimbus_portal_client: | build deps
	+ echo -e $(BUILD_MSG) "build/$@" && \
		MAKE="$(MAKE)" V="$(V)" $(ENV_SCRIPT) vendor/nimbus-eth2/scripts/compile_nim_program.sh \
		$@ "portal/client/$@.nim" $(NIM_PARAMS) -d:chronicles_log_level=TRACE && \
		echo -e $(BUILD_END_MSG) "build/$@"

# alias for nimbus_portal_client
portal: | nimbus_portal_client

# primitive reproducibility test for nimbus_portal_client
portal-test-reproducibility:
	+ [ -e build/portal ] || $(MAKE) V=0 nimbus_portal_client; \
		MD5SUM1=$$($(MD5SUM) build/nimbus_portal_client | cut -d ' ' -f 1) && \
		rm -rf nimcache/*/nimbus_portal_client && \
		$(MAKE) V=0 nimbus_portal_client && \
		MD5SUM2=$$($(MD5SUM) build/nimbus_portal_client | cut -d ' ' -f 1) && \
		[ "$$MD5SUM1" = "$$MD5SUM2" ] && echo -e "\e[92mSuccess: identical binaries.\e[39m" || \
			{ echo -e "\e[91mFailure: the binary changed between builds.\e[39m"; exit 1; }

# builds and runs the Portal test suite
all_portal_tests: | build deps
	echo -e $(BUILD_MSG) "build/$@" && \
	$(ENV_SCRIPT) $(NIMC) c -r $(NIM_PARAMS) -d:chronicles_log_level=ERROR -o:build/$@ "portal/tests/$@.nim"

# alias for all_portal_tests
portal-test: | all_portal_tests

# builds the Portal tools, wherever they are
$(PORTAL_TOOLS): | build deps
	+ for D in $(PORTAL_TOOLS_DIRS); do [ -e "$${D}/$@.nim" ] && TOOL_DIR="$${D}" && break; done && \
		echo -e $(BUILD_MSG) "build/$@" && \
		MAKE="$(MAKE)" V="$(V)" $(ENV_SCRIPT) vendor/nimbus-eth2/scripts/compile_nim_program.sh \
		$@ "$${TOOL_DIR}/$@.nim" $(NIM_PARAMS) -d:chronicles_log_level=TRACE && \
		echo -e $(BUILD_END_MSG) "build/$@"

# builds all the Portal tools
portal-tools: | $(PORTAL_TOOLS)

# Build test_portal_testnet
test_portal_testnet: | build deps
	+ echo -e $(BUILD_MSG) "build/$@" && \
		$(ENV_SCRIPT) $(NIMC) c $(NIM_PARAMS) -o:build/$@ "portal/scripts/$@.nim"

# builds the uTP test app
utp-test-app: | build deps
	$(ENV_SCRIPT) $(NIMC) utp_test_app $(NIM_PARAMS) nimbus.nims

# builds and runs the utp integration test suite
utp-test: | build deps
	$(ENV_SCRIPT) $(NIMC) utp_test $(NIM_PARAMS) nimbus.nims

# Deprecated legacy targets, to be removed sometime in the future

# Legacy target, same as nimbus_portal_client, deprecated
fluffy: | build deps
	+ echo -e "\033[0;31mWarning:\033[0m The fluffy target and binary is deprecated, use 'make nimbus_portal_client' instead"
	+ echo -e $(BUILD_MSG) "build/$@" && \
		MAKE="$(MAKE)" V="$(V)" $(ENV_SCRIPT) vendor/nimbus-eth2/scripts/compile_nim_program.sh \
		$@ "portal/client/nimbus_portal_client.nim" $(NIM_PARAMS) -d:chronicles_log_level=TRACE && \
		echo -e $(BUILD_END_MSG) "build/$@"

# Legacy target, same as nimbus_portal_bridge, deprecated
portal_bridge: | build deps
	+ echo -e "\033[0;31mWarning:\033[0m The portal_bridge target and binary is deprecated, use 'make nimbus_portal_bridge' instead"
	+ echo -e $(BUILD_MSG) "build/$@" && \
		MAKE="$(MAKE)" V="$(V)" $(ENV_SCRIPT) vendor/nimbus-eth2/scripts/compile_nim_program.sh \
		$@ "portal/bridge/nimbus_portal_bridge.nim" $(NIM_PARAMS) -d:chronicles_log_level=TRACE && \
		echo -e $(BUILD_END_MSG) "build/$@"

# Nimbus Verified Proxy related targets

nimbus_verified_proxy: | build deps
	+ echo -e $(BUILD_MSG) "build/$@" && \
		MAKE="$(MAKE)" V="$(V)" $(ENV_SCRIPT) vendor/nimbus-eth2/scripts/compile_nim_program.sh \
		$@ "verified_proxy/nimbus_verified_proxy.nim" $(NIM_PARAMS) -d:chronicles_log_level=TRACE && \
		echo -e $(BUILD_END_MSG) "build/$@"

nimbus_verified_proxy_test: | build deps
	+ echo -e $(BUILD_MSG) "build/$@" && \
		$(ENV_SCRIPT) $(NIMC) c -r $(NIM_PARAMS) verified_proxy/tests/all_proxy_tests.nim
		rm verified_proxy/tests/all_proxy_tests

$(VERIF_PROXY_OUT_PATH)/libverifproxy.a:
	+ echo -e $(BUILD_MSG) "build/libverifproxy" && \
		$(ENV_SCRIPT) $(NIMC) c \
		--out:$@ \
		$(NIM_PARAMS) \
		verified_proxy/library/verifproxy.nim
	cp verified_proxy/library/verifproxy.h $(VERIF_PROXY_OUT_PATH)/

libverifproxy: | build deps
libverifproxy: $(VERIF_PROXY_OUT_PATH)/libverifproxy.a

libverifproxy_test: $(VERIF_PROXY_OUT_PATH)/libverifproxy.a
	+ $(CC) -I$(VERIF_PROXY_OUT_PATH) -L$(VERIF_PROXY_OUT_PATH) \
		-Wno-incompatible-pointer-types \
		-o build/$@ \
		verified_proxy/tests/test_api.c \
		-lverifproxy $(VERIFPROXY_LDFLAGS)
	./build/$@

GO_BINDINGS_DIR  := verified_proxy/library/bindings/go
GO_LIB_DIR       := $(GO_BINDINGS_DIR)/verifproxy/lib

nimbus_verified_proxy_go_test: $(VERIF_PROXY_OUT_PATH)/libverifproxy.a
	echo -e $(BUILD_MSG) "go test $(GO_BINDINGS_DIR)" && \
		mkdir -p "$(GO_LIB_DIR)" && \
		cp "$(VERIF_PROXY_OUT_PATH)/libverifproxy.a" \
		   "$(GO_LIB_DIR)/libverifproxy.a" && \
		cp verified_proxy/library/verifproxy.h \
		   "$(GO_LIB_DIR)/verifproxy.h" && \
		cd "$(GO_BINDINGS_DIR)" && \
		go test ./...

nimbus_verified_proxy_wasm: | build deps
	@mkdir -p $(CURDIR)/build/$@
	+ echo -e $(BUILD_MSG) "build/$@" && \
		$(ENV_SCRIPT) $(NIMC) c \
		-d:emscripten \
		-d:release \
		-d:disable_libbacktrace \
		-o:"$(CURDIR)/build/$@/verifproxy_wasm.js" \
		verified_proxy/library/bindings/wasm/verifproxy_wasm.nim
	cp verified_proxy/library/bindings/wasm/verifproxy.js $(CURDIR)/build/$@/

nimbus_verified_proxy_wasm_debug: | build deps
	@mkdir -p $(CURDIR)/build/$@
	+ echo -e $(BUILD_MSG) "build/$@" && \
		$(ENV_SCRIPT) $(NIMC) c \
		-d:emscripten \
		-d:debug \
		-d:disable_libbacktrace \
		-o:"$(CURDIR)/build/$@/verifproxy_wasm.js" \
		verified_proxy/library/bindings/wasm/verifproxy_wasm.nim
	cp verified_proxy/library/bindings/wasm/verifproxy.js $(CURDIR)/build/$@/

nimbus_verified_proxy_wasm_test: nimbus_verified_proxy_wasm
	+ echo -e $(BUILD_MSG) "node --test verified_proxy/library/bindings/wasm/tests" && \
		VERIFPROXY_WASM_DIR="$(CURDIR)/build/nimbus_verified_proxy_wasm" \
		node --test verified_proxy/library/bindings/wasm/tests/verifproxy.test.js

# Stateless related targets

# The environment a zkVM guest runs in: single-threaded, no signals, no C++
# runtime. Deliberately says nothing about which machine it targets, so a native
# build can use the same set.
STATELESS_GUEST_FLAGS := \
	--hints:off --mm:arc -d:useMalloc \
	-d:chronicles_enabled:off -d:keccakCacheEnabled:false -d:senderCacheEnabled:false \
	-u:metrics --threads:off --stackTrace:off -d:disable_libbacktrace \
	-d:enable_mcl_lib=false -d:noSignalHandler

# Kept separate from the flags above since it differs per zkVM, eg:
#   make STATELESS_GUEST_CPU=riscv32 stateless_guest_baremetal
STATELESS_GUEST_CPU ?= riscv64

stateless_guest_baremetal: | build deps
	$(ENV_SCRIPT) $(NIMC) c $(STATELESS_GUEST_FLAGS) --cpu:$(STATELESS_GUEST_CPU) --os:any --compileOnly --genScript "execution_chain/stateless/stateless_guest.nim"

# The guest as an ordinary host binary, with zkvm_io_stdio.c supplying read_input
# and write_output over stdin/stdout in place of a zkVM runtime.
stateless_guest_native: | build deps
	+ echo -e $(BUILD_MSG) "build/$@" && \
		$(ENV_SCRIPT) $(NIMC) c $(NIM_PARAMS) $(STATELESS_GUEST_FLAGS) --compile:"execution_chain/stateless/zkvm/native/zkvm_io_stdio.c" -o:build/$@ "execution_chain/stateless/stateless_guest.nim" && \
		echo -e $(BUILD_END_MSG) "build/$@"

# Everything for building the guest into a zkVM ELF, one file per vendor.
# Included here so it can use ENV_SCRIPT, NIMC and STATELESS_GUEST_FLAGS.
include execution_chain/stateless/zkvm/zkvm.mk

# Two runs: the full suite with standard flags, then the guest specific test
# with flags closer to the zkVM guest.
stateless_execution_test: | build deps
	+ echo -e $(BUILD_MSG) "build/$@" && \
		$(ENV_SCRIPT) $(NIMC) c -r $(NIM_PARAMS) -d:chronicles_log_level=ERROR -o:build/$@ "tests/test_stateless/test_stateless_execution.nim" && \
		echo -e $(BUILD_END_MSG) "build/$@" && \
	+ echo -e $(BUILD_MSG) "build/$@_guest" && \
		$(ENV_SCRIPT) $(NIMC) c -r $(NIM_PARAMS) $(STATELESS_GUEST_FLAGS) -o:build/$@_guest "tests/test_stateless/test_stateless_execution_guest.nim" && \
		echo -e $(BUILD_END_MSG) "build/$@_guest"

# EEST standalone targets - build the module binary for each category
eest_engine eest_blockchain eest_txpool: | build deps rocksdb
	+ echo -e $(BUILD_MSG) "build/$@" && \
		MAKE="$(MAKE)" V="$(V)" $(ENV_SCRIPT) vendor/nimbus-eth2/scripts/compile_nim_program.sh \
		$@ "tests/eest/$@.nim" $(NIM_PARAMS) -d:chronicles_log_level=FATAL && \
		echo -e $(BUILD_END_MSG) "build/$@"

# EEST test binary targets - build the test binary for each category (no fixtures,
# so the fixture download can run in parallel with the build)
eest_engine_build eest_blockchain_build eest_txpool_build eest_stateless_execution_build eest_benchmark_build eest_benchmark_engine_build eest_zkevm_benchmark_build: | build deps rocksdb
	+ echo -e $(BUILD_MSG) "build/$(patsubst %_build,%_test,$@)" && \
		MAKE="$(MAKE)" V="$(V)" $(ENV_SCRIPT) vendor/nimbus-eth2/scripts/compile_nim_program.sh \
		$(patsubst %_build,%_test,$@) "tests/eest/$(patsubst %_build,%_test,$@).nim" $(NIM_PARAMS) -d:chronicles_log_level=FATAL && \
		echo -e $(BUILD_END_MSG) "build/$(patsubst %_build,%_test,$@)"

# These two aggregate suites don't follow the "eest_<category>_test.nim" naming
eest_full_build: | build deps rocksdb
	+ echo -e $(BUILD_MSG) "build/eest_full_test" && \
		MAKE="$(MAKE)" V="$(V)" $(ENV_SCRIPT) vendor/nimbus-eth2/scripts/compile_nim_program.sh \
		eest_full_test "tests/eest/all_eest_tests.nim" $(NIM_PARAMS) -d:chronicles_log_level=FATAL -d:useGcAssert -d:useSysAssert && \
		echo -e $(BUILD_END_MSG) "build/eest_full_test"

eest_tool_build: | build deps rocksdb
	+ echo -e $(BUILD_MSG) "build/eest_tool_test" && \
		MAKE="$(MAKE)" V="$(V)" $(ENV_SCRIPT) vendor/nimbus-eth2/scripts/compile_nim_program.sh \
		eest_tool_test "tests/eest/eest_tool_tests.nim" $(NIM_PARAMS) -d:chronicles_log_level=FATAL && \
		echo -e $(BUILD_END_MSG) "build/eest_tool_test"

# EEST test suite targets - run the built test binary for each category
eest_engine_test: eest_engine_build | build deps eest
	build/eest_engine_test

eest_blockchain_test: eest_blockchain_build | build deps eest
	build/eest_blockchain_test

eest_txpool_test: eest_txpool_build | build deps eest
	build/eest_txpool_test

eest_stateless_execution_test: eest_stateless_execution_build | build deps eest
	build/eest_stateless_execution_test

eest_benchmark_test: eest_benchmark_build | build deps eest_benchmark_fixtures
	build/eest_benchmark_test

eest_benchmark_engine_test: eest_benchmark_engine_build | build deps eest_benchmark_fixtures
	build/eest_benchmark_engine_test

eest_zkevm_benchmark_test: eest_zkevm_benchmark_build | build deps eest_zkevm_benchmark_fixtures
	build/eest_zkevm_benchmark_test

eest_full_test: eest_full_build | build deps eest
	build/eest_full_test

eest_tool_test: eest_tool_build | build deps eest
	build/eest_tool_test

# Some tools below don't use `compile_nim_program` since they don't go into the
# `build` folder - moving them is likely a good idea but requires changing their
# lookup logic
# builds transition tool
t8n: | build deps
	echo -e $(BUILD_MSG) "build/$@" && \
		$(ENV_SCRIPT) $(NIMC) c $(NIM_PARAMS) $(T8N_PARAMS) "tools/t8n/$@.nim"

# builds and runs transition tool test suite
t8n_test: | build deps t8n
	echo -e $(BUILD_MSG) "build/$@" && \
		$(ENV_SCRIPT) $(NIMC) c -r $(NIM_PARAMS) -d:chronicles_default_output_device=stderr "tools/t8n/$@.nim"

# builds evm state test tool
evmstate: | build deps rocksdb
	echo -e $(BUILD_MSG) "build/$@" && \
		$(ENV_SCRIPT) $(NIMC) c $(NIM_PARAMS) "tools/evmstate/$@.nim"

# builds the EEST blocktest and enginetest runner
test_runner: | build deps rocksdb
	echo -e $(BUILD_MSG) "build/$@" && \
		$(ENV_SCRIPT) $(NIMC) c $(NIM_PARAMS) -o:build/$@ "tools/test_runner/$@.nim"

# builds the EEST runner and runs its test suite
test_runner_test: | build deps test_runner
	echo -e $(BUILD_MSG) "build/$@" && \
		$(ENV_SCRIPT) $(NIMC) c -r $(NIM_PARAMS) -o:build/$@ "tools/test_runner/$@.nim"

# builds and runs evm state tool test suite
evmstate_test: | build deps evmstate
	echo -e $(BUILD_MSG) "build/$@" && \
		$(ENV_SCRIPT) $(NIMC) c -r $(NIM_PARAMS) "tools/evmstate/$@.nim"

# builds txparse tool
txparse: | build deps
	$(ENV_SCRIPT) $(NIMC) c $(NIM_PARAMS) "tools/txparse/$@.nim"

# usual cleaning
clean: | clean-common
	rm -rf build/{nimbus,nimbus_execution_client,nimbus_portal_client,fluffy,portal_bridge,libverifproxy,nimbus_verified_proxy,$(TOOLS_CSV),$(PORTAL_TOOLS_CSV),all_tests,test_kvstore_rocksdb,test_rpc,all_portal_tests,all_history_network_custom_chain_tests,test_portal_testnet,utp_test_app,utp_test,jemalloc,*.dSYM}
	rm -rf tools/t8n/{t8n,t8n_test}
	rm -rf tools/evmstate/{evmstate,evmstate_test}
	rm -rf tests/fixtures/eest

# Note about building Nimbus as a library:
#
# There were `wrappers`, `wrappers-static`, `libnimbus.so` and `libnimbus.a`
# target scripts here, and C and Go examples for calling the Nimbus library in
# directory `wrappers/`.  They have been removed because they only wrapped
# Whisper protocol support, which has been removed as it is obsolete.
#
# This note is kept so that anyone wanting to build Nimbus as a library or call
# from C or Go will know it has been done before.  The previous working version
# can be found in Git history.  Look for the `nimbus-eth1` commit that adds
# this comment and removes `wrappers/*`.

dist-linux-amd64:
	+ MAKE="$(MAKE)" \
		scripts/make_dist.sh linux-amd64

dist-linux-arm64:
	+ MAKE="$(MAKE)" \
		scripts/make_dist.sh linux-arm64

dist-windows-amd64:
	+ MAKE="$(MAKE)" \
		scripts/make_dist.sh windows-amd64

dist-macos-arm64:
	+ MAKE="$(MAKE)" \
		scripts/make_dist.sh macos-arm64

dist:
	+ $(MAKE) --no-print-directory dist-linux-amd64
	+ $(MAKE) --no-print-directory dist-linux-arm64
	+ $(MAKE) --no-print-directory dist-windows-amd64
	+ $(MAKE) --no-print-directory dist-macos-arm64

endif # "variables.mk" was not included
