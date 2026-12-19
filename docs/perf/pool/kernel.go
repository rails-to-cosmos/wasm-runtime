package main

var buf [262144]byte

func kernel(data []byte, rounds int32) int32 {
	var total uint32
	if rounds == 0 {
		for _, c := range data {
			if c == 'x' {
				total++
			}
		}
	} else {
		for _, c := range data {
			v := uint32(c)
			for j := int32(0); j < rounds; j++ {
				v = (v^(v>>13))*16777619 + 7
			}
			total += v
		}
	}
	return int32(total)
}
