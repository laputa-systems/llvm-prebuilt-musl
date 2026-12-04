NR > 1 && !(NR == 2 && dylib) &&
    $1 != "/usr/lib/libSystem.B.dylib" &&
    $1 != "/usr/lib/libc++.1.dylib" &&
    !(path == "bin/dsymutil" && $1 == "/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation") {
    print
    exit 1
}
