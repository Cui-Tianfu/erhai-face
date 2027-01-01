BUILD_DIR := build
SWIFT_SOURCES := $(wildcard Sources/erhai-face/*.swift)
ORT_OBJ := $(BUILD_DIR)/ort_shim.o
ORT_INC := /opt/homebrew/opt/onnxruntime/include/onnxruntime
ORT_LIB := /opt/homebrew/opt/onnxruntime/lib
BIN := $(BUILD_DIR)/erhai-face
PAM_SO := $(BUILD_DIR)/pam_erhaiface.so

FRAMEWORKS := -framework Foundation -framework AppKit -framework SwiftUI -framework AVFoundation -framework Vision -framework CoreML -framework CoreGraphics -framework CoreImage -framework CoreVideo -framework ImageIO -framework Accelerate -framework Security -framework ApplicationServices -framework IOKit

.PHONY: all clean download-models install-sudo uninstall-sudo install-daemon uninstall-daemon uninstall

all: $(BIN) $(PAM_SO)

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(ORT_OBJ): Sources/erhai-face/ort_shim.c Sources/erhai-face/ort_shim.h | $(BUILD_DIR)
	clang -O2 -Wall -Wextra -arch arm64 -I$(ORT_INC) -c Sources/erhai-face/ort_shim.c -o $(ORT_OBJ)

$(BIN): $(SWIFT_SOURCES) $(ORT_OBJ) Sources/erhai-face/ort_shim.h Info.plist | $(BUILD_DIR)
	swiftc -O -target arm64-apple-macosx15.0 \
		-import-objc-header Sources/erhai-face/ort_shim.h \
		$(SWIFT_SOURCES) $(ORT_OBJ) $(FRAMEWORKS) \
		-L$(ORT_LIB) -lonnxruntime \
		-Xlinker -rpath -Xlinker $(ORT_LIB) \
		-Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist \
		-o $(BIN)
	codesign --force --sign - --identifier com.erhai.face-unlock $(BIN)

$(PAM_SO): pam/pam_erhaiface.c | $(BUILD_DIR)
	clang -O2 -Wall -Wextra -arch arm64 -dynamiclib -install_name /usr/local/lib/pam/pam_erhaiface.so -lpam pam/pam_erhaiface.c -o $(PAM_SO)

download-models:
	bash scripts/download-models.sh

install-sudo: all
	bash scripts/install-sudo.sh

uninstall-sudo:
	bash scripts/uninstall-sudo.sh

install-daemon: $(BIN)
	bash scripts/install-daemon.sh

uninstall-daemon:
	bash scripts/uninstall-daemon.sh

uninstall:
	bash scripts/uninstall-all.sh

# Synthetic frames and a temporary template store; no camera or login credentials required.
.PHONY: test-preview
test-preview: $(ORT_OBJ) | $(BUILD_DIR)
	swiftc -target arm64-apple-macosx15.0 -parse-as-library \
		-import-objc-header Sources/erhai-face/ort_shim.h \
		Sources/erhai-face/Config.swift Sources/erhai-face/FaceEngine.swift Sources/erhai-face/EnrollmentCapture.swift \
		Tests/EnrollmentPreview.swift $(ORT_OBJ) $(FRAMEWORKS) \
		-L$(ORT_LIB) -lonnxruntime -Xlinker -rpath -Xlinker $(ORT_LIB) \
		-o $(BUILD_DIR)/test-preview
	$(BUILD_DIR)/test-preview

clean:
	rm -rf $(BUILD_DIR)
