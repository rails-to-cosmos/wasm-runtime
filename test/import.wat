(module
  (import "source" "memory" (memory 1))
  (func (export "spin")
    (i32.store8 (i32.const 0) (i32.const 99))
    (loop $again (br $again))))
