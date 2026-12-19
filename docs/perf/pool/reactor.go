package main

import "unsafe"

func main() {}

//go:wasmexport og_alloc
func alloc(n int32) int32 {
	if n < 0 || int(n) > len(buf) {
		panic("oversize")
	}
	return int32(uintptr(unsafe.Pointer(&buf[0])))
}

//go:wasmexport og_free
func free(p, n int32) {}

//go:wasmexport run
func run(p, n, r int32) int32 { return kernel(buf[:n], r) }

//go:wasmexport resident
func resident(n, r int32) int32 { return kernel(buf[:n], r) }

//go:wasmexport workers
func workers(n, r, k int32) int32 {
	ch := make(chan int32, k)
	for i := int32(0); i < k; i++ {
		go func(i int32) { ch <- kernel(buf[i*n/k:(i+1)*n/k], r) }(i)
	}
	var result int32
	for i := int32(0); i < k; i++ {
		result += <-ch
	}
	return result
}
