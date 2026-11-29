DOCKER := $(shell { command -v podman || command -v docker; })
TIMESTAMP := $(shell date -u +"%Y%m%d%H%M")
COMMIT := $(shell git rev-parse --short HEAD 2>/dev/null)
# The build image, read from the Dockerfile's one pin (tools/check_image_pin.py).
ZMK_IMAGE := $(shell sed -n 's/^FROM //p' Dockerfile)
ifeq ($(shell uname),Darwin)
SELINUX1 :=
SELINUX2 :=
else
SELINUX1 := :z
SELINUX2 := ,z
endif

.PHONY: all left clean_firmware clean_image clean

# config/version.dtsi is committed EMPTY and generated per build (bin/get_version_local.sh). The
# recipe restores it on EVERY exit, green or red, so a failed build never leaves the generated
# macro in the tree for the next commit to carry (HS.ADV360PROZMK; tools/check_keymap_build.sh
# --probe proves it). $(1) is BUILD_RIGHT.
define build_firmware
	bin/get_version_local.sh clique >/dev/null \
	&& $(DOCKER) build --tag zmk --file Dockerfile . \
	&& $(DOCKER) run --rm -it --name zmk \
		-v $(PWD)/firmware:/app/firmware$(SELINUX1) \
		-v $(PWD)/config:/app/config:ro$(SELINUX2) \
		-e TIMESTAMP=$(TIMESTAMP) \
		-e COMMIT=$(COMMIT) \
		-e BUILD_RIGHT=$(1) \
		zmk; \
	status=$$?; git checkout config/version.dtsi; exit $$status
endef

all:
	$(call build_firmware,true)

left:
	$(call build_firmware,false)

clean_firmware:
	rm -f firmware/*.uf2

clean_image:
	$(DOCKER) image rm zmk $(ZMK_IMAGE)

clean: clean_firmware clean_image
