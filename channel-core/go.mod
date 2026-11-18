module sshmon/channelcore

go 1.25.0

require github.com/xen0bit/veepin v0.0.0

require (
 golang.org/x/crypto v0.55.0 // indirect
 golang.org/x/sys v0.47.0
)

replace github.com/xen0bit/veepin => ./third_party/veepin
