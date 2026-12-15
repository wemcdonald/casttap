.PHONY: build driver app test test-swift test-driver install-driver uninstall-driver install-app clean

build: app

driver:
	./Scripts/build-driver.sh

app:
	./Scripts/build-app.sh

test: test-driver test-swift

test-driver:
	./Scripts/test-driver.sh

test-swift:
	mkdir -p /tmp/ct-cache /tmp/ct-tmp
	CLANG_MODULE_CACHE_PATH=/tmp/ct-cache \
	SWIFT_MODULE_CACHE_PATH=/tmp/ct-cache \
	TMPDIR=/tmp/ct-tmp \
	swift test --disable-sandbox -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing

install-driver: driver
	./Scripts/install-driver.sh

uninstall-driver:
	./Scripts/uninstall-driver.sh

install-app: app
	rm -rf /Applications/CastTap.app
	cp -R build/CastTap.app /Applications/CastTap.app
	@echo "Installed /Applications/CastTap.app"

clean:
	rm -rf build .build
