# tinyBell build. Local test on the host SDK; release build targets the
# child Mac (Intel, macOS 10.13). Set SDKROOT to a 10.13-capable SDK on
# the build host when cross-building.
TARGET = x86_64-apple-macosx10.13

.PHONY: test build release clean

test:
	swift test

build:
	swift build

release:
	swiftc -O -target $(TARGET) -o .build/tinybelld \
		Sources/TinyBellCore/*.swift Sources/tinybelld/*.swift
	swiftc -O -target $(TARGET) -o .build/tinybell-screen \
		Sources/TinyBellCore/*.swift Sources/tinybell-screen/*.swift

clean:
	rm -rf .build
