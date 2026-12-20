#import "Basic";

#if OS == .ANDROID {
    #import "Android"()(main);
}

main :: () {
    log("Hello from % (%)!", OS, CPU);
}
