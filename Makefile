PROJECT       := SwiftAmbientCockpit
SCHEME        := SwiftAmbientCockpit
XCODEPROJ     := $(PROJECT).xcodeproj
DERIVED_DATA  := build
DIST_DIR      := dist
APP_PATH      := $(DERIVED_DATA)/Build/Products/Release-iphoneos/$(PROJECT).app
UNSIGNED_IPA  := $(DIST_DIR)/SwiftAmbientCockpit-iPadOS15-Jailbreak.ipa
C_TEST_BIN    := /tmp/c_btstack_wire_test
C_TEST_SRCS   := SwiftAmbientCockpit/Transport/BTstack/BTstackWireProtocol.c Tests/c_btstack_wire_test.c

.PHONY: test-c generate build-ipa clean

test-c:
	clang -std=c99 -Wall -Wextra -Werror $(C_TEST_SRCS) -o $(C_TEST_BIN) && $(C_TEST_BIN)

generate:
	xcodegen generate

build-ipa: generate
	xcodebuild build \
		-project $(XCODEPROJ) \
		-scheme $(SCHEME) \
		-configuration Release \
		-sdk iphoneos \
		-arch arm64 \
		-derivedDataPath $(DERIVED_DATA) \
		CODE_SIGNING_IDENTITY="" \
		CODE_SIGNING_REQUIRED=NO \
		CODE_SIGNING_ALLOWED=NO
	@rm -rf $(DIST_DIR)/unsigned
	@mkdir -p $(DIST_DIR)/unsigned/Payload
	cp -R $(APP_PATH) $(DIST_DIR)/unsigned/Payload/
	cd $(DIST_DIR)/unsigned && zip -qry ../SwiftAmbientCockpit-iPadOS15-Jailbreak.ipa Payload
	@echo "Unsigned IPA created: $(UNSIGNED_IPA)"

clean:
	rm -rf $(DERIVED_DATA) $(DIST_DIR) $(XCODEPROJ) $(C_TEST_BIN)
