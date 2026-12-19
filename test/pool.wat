(module
  (memory (export "memory") 1)
  (global $n (mut i32) (i32.const 0))
  (func (export "_initialize") i32.const 1 global.set $n)
  (func (export "set") (param i32) local.get 0 global.set $n)
  (func (export "get") (result i32) global.get $n)
  (func (export "grow") (param i32) (result i32) local.get 0 memory.grow)
  (func (export "spin") (loop $again br $again)))
