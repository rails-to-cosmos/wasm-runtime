(module
  (func (export "echo") (param f32 f64 externref) (result f32 f64 externref)
    local.get 0 local.get 1 local.get 2)
  (global $saved (mut externref) (ref.null extern))
  (func (export "save") (param externref) local.get 0 global.set $saved)
  (func (export "get") (result externref) global.get $saved)
  (type $answer (func (result i32)))
  (func $answer (type $answer) i32.const 42)
  (elem declare func $answer)
  (table 1 funcref)
  (func (export "function") (result funcref) ref.func $answer)
  (func (export "apply") (param funcref) (result i32)
    i32.const 0 local.get 0 table.set
    i32.const 0 call_indirect (type $answer)))
