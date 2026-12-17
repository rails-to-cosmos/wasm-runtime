.text
.functype replay_position (i32) -> (i32)
.globl replay_page
replay_page:
.functype replay_page (i32) -> (i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32, i32)
.irp delta,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
  local.get 0
  i32.const \delta
  i32.add
  call replay_position
.endr
  end_function
