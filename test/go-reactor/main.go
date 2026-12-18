package main

import (
	"bytes"
	"unsafe"
)

var scratch [64]byte
var initialized int32

func init() {
	initialized++
}

func main() {}

//go:wasmexport initialized
func initializationCount() int32 {
	return initialized
}

//go:wasmexport count_x
func countX(_ int32, length int32) int32 {
	return int32(bytes.Count(scratch[:length], []byte{'x'}))
}

//go:wasmexport og_alloc
func alloc(length int32) int32 {
	if length < 0 || length > int32(len(scratch)) {
		return -1
	}
	return int32(uintptr(unsafe.Pointer(&scratch[0])))
}

//go:wasmexport og_free
func free(_, _ int32) {}
