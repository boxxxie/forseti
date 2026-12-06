package forseti

import "core:mem"

Opcode :: enum u8 {
	Halt = 0,
	Load_Const,
	Load_Var,
	Move,
	Load_Field,
	Add,
	Sub,
	Mul,
	Div,
	Mod,
	Neg,
	Eq,
	Neq,
	Lt,
	Lte,
	Gt,
	Gte,
	Not,
	And,
	Or,
	Jmp,
	Jmp_If_False,
	Jmp_If_True,
	Decide_Call,
	Load_Decide_Out,
	In_Range,
	Str_Lower,
	Str_Upper,
	Str_Len,
	Str_Starts_With,
	Str_Contains,
	Math_Abs,
	Math_Min,
	Math_Max,
}

Instruction :: struct {
	op:  Opcode,
	dst: u8,
	lhs: u8,
	rhs: u8,
}
#assert(size_of(Instruction) == 4)

Vm_Error :: enum u8 {
	None = 0,
	Register_Overflow,
	Unsupported_Expr,
	Trap_Div_By_Zero,
	Trap_Int_Overflow,
	Type_Mismatch,
	Step_Limit_Exceeded,
	Unknown_Table,
	Missing_Field,
}

Field_Access_Desc :: struct {
	fact_slot:     u8,
	field_idx:     i16,
	segments:      []string,
	seg_hashes:    []Prehashed_Key,
	expected_type: Type_Kind,
}

Decide_Arg_Spec :: struct {
	col_idx: u8,
	reg:     u8,
}

Decide_Call_Desc :: struct {
	table_idx:   u32,
	result_slot: u8,
	args:        []Decide_Arg_Spec,
}

Range_Desc :: struct {
	lo:     Value,
	hi:     Value,
	lo_inc: bool,
	hi_inc: bool,
}

Bytecode_Program :: struct {
	code:         []Instruction,
	consts:       []Value,
	field_refs:   []Field_Access_Desc,
	decide_calls: []Decide_Call_Desc,
	ranges:       []Range_Desc,
	max_regs:     u16,
	allocator:    mem.Allocator,
}

Vm_Fact_Slot_Desc :: struct {
	var_name:  String_Id,
	schema_id: Schema_Id,
}

Vm_Decide_Slot_Desc :: struct {
	var_name:  String_Id,
	table_idx: u32,
}

Vm_Compile_Env :: struct {
	ir:           ^Rulebase_IR,
	tables:       []Compiled_Table,
	var_names:    map[String_Id]u8,
	fact_descs:   []Vm_Fact_Slot_Desc,
	decide_descs: []Vm_Decide_Slot_Desc,
}

@(private)
Reg_Alloc :: struct {
	used:     [256]bool,
	max_used: u16,
}

@(private)
reg_alloc :: proc(ra: ^Reg_Alloc) -> (reg: u8, ok: bool) {
	for i := 0; i < 256; i += 1 {
		if !ra.used[i] {
			ra.used[i] = true
			if u16(i + 1) > ra.max_used {
				ra.max_used = u16(i + 1)
			}
			return u8(i), true
		}
	}
	return 0, false
}

@(private)
reg_free :: proc(ra: ^Reg_Alloc, reg: u8) {
	ra.used[reg] = false
}

@(private)
Vm_Compiler :: struct {
	env:           ^Vm_Compile_Env,
	ra:            Reg_Alloc,
	code:          [dynamic]Instruction,
	consts:        [dynamic]Value,
	field_refs:    [dynamic]Field_Access_Desc,
	decide_calls:  [dynamic]Decide_Call_Desc,
	ranges:        [dynamic]Range_Desc,
	tmp_segs:      [dynamic]String_Id,
	tmp_end_jmps:  [dynamic]int,
	scratch_alloc: mem.Allocator,
	alloc:         mem.Allocator,
}

vm_program_destroy :: proc(p: ^Bytecode_Program) {
	if p == nil {
		return
	}
	if p.allocator.procedure != nil {
		for fr in p.field_refs {
			delete(fr.segments, p.allocator)
			delete(fr.seg_hashes, p.allocator)
		}
		for dc in p.decide_calls {
			delete(dc.args, p.allocator)
		}
		delete(p.code, p.allocator)
		delete(p.consts, p.allocator)
		delete(p.field_refs, p.allocator)
		delete(p.decide_calls, p.allocator)
		delete(p.ranges, p.allocator)
	}
	p^ = {}
}

@(private)
vmc_add_const :: proc(c: ^Vm_Compiler, v: Value) -> (u16, Vm_Error) {
	for existing, i in c.consts {
		if existing == v {
			return u16(i), .None
		}
	}
	if len(c.consts) > int(max(u16)) {
		return 0, .Unsupported_Expr
	}
	idx := u16(len(c.consts))
	append(&c.consts, v)
	return idx, .None
}

@(private)
vmc_emit_load_const :: proc(c: ^Vm_Compiler, dst: u8, v: Value) -> Vm_Error {
	idx := vmc_add_const(c, v) or_return
	append(&c.code, Instruction{
		op  = .Load_Const,
		dst = dst,
		lhs = u8(idx >> 8),
		rhs = u8(idx & 0xff),
	})
	return .None
}

@(private)
vmc_find_table :: proc(c: ^Vm_Compiler, name: String_Id) -> (u32, bool) {
	target := ir_string(c.env.ir, name)
	for &tbl, i in c.env.tables {
		if interner_get(&tbl.interner, tbl.table_name) == target || target == compiled_table_string(&tbl, tbl.table_name) {
			return u32(i), true
		}
	}
	for tbl, i in c.env.ir.tables {
		if tbl.name == name {
			return u32(i), true
		}
	}
	return 0, false
}

@(private)
vmc_collect_field_chain :: proc(
	c: ^Vm_Compiler,
	eid: Expr_Id,
	segs_out: ^[dynamic]String_Id,
) -> (base: Expr_Id, ok: bool) {
	cur := eid
	depth := 0
	for cur != INVALID_EXPR && int(cur) < len(c.env.ir.exprs) {
		depth += 1
		if depth > 64 {
			return INVALID_EXPR, false
		}
		e := c.env.ir.exprs[cur]
		if e.kind == .Field_Access {
			append(segs_out, e.str_id)
			cur = e.lhs
			continue
		}
		// Reverse collected segments in place so root field comes first.
		n := len(segs_out)
		for i := 0; i < n / 2; i += 1 {
			segs_out[i], segs_out[n - 1 - i] = segs_out[n - 1 - i], segs_out[i]
		}
		return cur, true
	}
	return INVALID_EXPR, false
}

@(private)
vmc_compile_field_access :: proc(c: ^Vm_Compiler, eid: Expr_Id) -> (reg: u8, err: Vm_Error) {
	clear(&c.tmp_segs)
	base_eid, chain_ok := vmc_collect_field_chain(c, eid, &c.tmp_segs)
	if !chain_ok || base_eid == INVALID_EXPR || len(c.tmp_segs) == 0 {
		return 0, .Unsupported_Expr
	}
	segs := c.tmp_segs[:]
	base_expr := c.env.ir.exprs[base_eid]
	if base_expr.kind != .Var {
		return 0, .Unsupported_Expr
	}

	// Check decide result slot first (e.g. `?gate.action`).
	if len(segs) == 1 {
		for dd, di in c.env.decide_descs {
			if dd.var_name == base_expr.str_id && int(dd.table_idx) < len(c.env.ir.tables) {
				tbl := c.env.ir.tables[dd.table_idx]
				col_idx, col_ok := find_table_col_idx(tbl.outputs, segs[0])
				if !col_ok {
					return 0, .Missing_Field
				}
				if di > int(max(u8)) || col_idx > int(max(u8)) {
					return 0, .Unsupported_Expr
				}
				r, r_ok := reg_alloc(&c.ra)
				if !r_ok {
					return 0, .Register_Overflow
				}
				append(&c.code, Instruction{
					op  = .Load_Decide_Out,
					dst = r,
					lhs = u8(di),
					rhs = u8(col_idx),
				})
				return r, .None
			}
		}
	}

	// Check bound pattern fact slots (e.g. `?raw.employees` or `?raw.address.country`).
	for fd, fi in c.env.fact_descs {
		if fd.var_name == base_expr.str_id {
			if len(c.field_refs) > int(max(u16)) || fi > int(max(u8)) {
				return 0, .Unsupported_Expr
			}
			field_idx := i16(-1)
			exp_type := Type_Kind.Unknown
			if len(segs) == 1 && u32(fd.schema_id) != INVALID_ID && int(fd.schema_id) < len(c.env.ir.schemas) {
				schema := c.env.ir.schemas[fd.schema_id]
				for f, sfi in schema.fields {
					if f.name == segs[0] {
						if sfi > int(max(i16)) {
							return 0, .Unsupported_Expr
						}
						field_idx = i16(sfi)
						exp_type = f.type.kind
						break
					}
				}
			}
			sub_alloc := c.scratch_alloc if c.scratch_alloc.procedure != nil else c.alloc
			str_segs := make([]string, len(segs), sub_alloc)
			seg_hashes := make([]Prehashed_Key, len(segs), sub_alloc)
			for sid, si in segs {
				s := ir_string(c.env.ir, sid)
				str_segs[si] = s
				seg_hashes[si] = prehashed_key_make(s)
			}
			ref_idx := u16(len(c.field_refs))
			append(&c.field_refs, Field_Access_Desc{
				fact_slot     = u8(fi),
				field_idx     = field_idx,
				segments      = str_segs,
				seg_hashes    = seg_hashes,
				expected_type = exp_type,
			})
			r, r_ok := reg_alloc(&c.ra)
			if !r_ok {
				return 0, .Register_Overflow
			}
			append(&c.code, Instruction{
				op  = .Load_Field,
				dst = r,
				lhs = u8(ref_idx >> 8),
				rhs = u8(ref_idx & 0xff),
			})
			return r, .None
		}
	}

	return 0, .Missing_Field
}

@(private)
find_table_col_idx :: proc(cols: []Table_Col_Def, name: String_Id) -> (int, bool) {
	for c, i in cols {
		if c.name == name {
			return i, true
		}
	}
	return -1, false
}

@(private)
vmc_compile_expr :: proc(c: ^Vm_Compiler, eid: Expr_Id) -> (reg: u8, err: Vm_Error) {
	if eid == INVALID_EXPR || int(eid) >= len(c.env.ir.exprs) {
		return 0, .Unsupported_Expr
	}
	e := c.env.ir.exprs[eid]
	switch e.kind {
	case .Invalid, .Wildcard, .Ident:
		return 0, .Unsupported_Expr

	case .Lit_Bool:
		r, ok := reg_alloc(&c.ra)
		if !ok {
			return 0, .Register_Overflow
		}
		if cerr := vmc_emit_load_const(c, r, e.bool_val); cerr != .None {
			reg_free(&c.ra, r)
			return 0, cerr
		}
		return r, .None

	case .Lit_Int:
		r, ok := reg_alloc(&c.ra)
		if !ok {
			return 0, .Register_Overflow
		}
		if cerr := vmc_emit_load_const(c, r, e.int_val); cerr != .None {
			reg_free(&c.ra, r)
			return 0, cerr
		}
		return r, .None

	case .Lit_Float:
		r, ok := reg_alloc(&c.ra)
		if !ok {
			return 0, .Register_Overflow
		}
		if cerr := vmc_emit_load_const(c, r, e.float_val); cerr != .None {
			reg_free(&c.ra, r)
			return 0, cerr
		}
		return r, .None

	case .Lit_String:
		r, ok := reg_alloc(&c.ra)
		if !ok {
			return 0, .Register_Overflow
		}
		if cerr := vmc_emit_load_const(c, r, e.str_id); cerr != .None {
			reg_free(&c.ra, r)
			return 0, cerr
		}
		return r, .None

	case .Var:
		slot, ok := c.env.var_names[e.str_id]
		if !ok {
			return 0, .Missing_Field
		}
		r, rok := reg_alloc(&c.ra)
		if !rok {
			return 0, .Register_Overflow
		}
		append(&c.code, Instruction{op = .Load_Var, dst = r, lhs = slot, rhs = 0})
		return r, .None

	case .Field_Access:
		return vmc_compile_field_access(c, eid)

	case .Unary:
		inner := vmc_compile_expr(c, e.lhs) or_return
		dst, ok := reg_alloc(&c.ra)
		if !ok {
			reg_free(&c.ra, inner)
			return 0, .Register_Overflow
		}
		op := Opcode.Neg if e.unary_op == .Neg else Opcode.Not
		append(&c.code, Instruction{op = op, dst = dst, lhs = inner, rhs = 0})
		reg_free(&c.ra, inner)
		return dst, .None

	case .Binary:
		if e.binary_op == .And || e.binary_op == .Or {
			lhs_r := vmc_compile_expr(c, e.lhs) or_return
			res_r, rok := reg_alloc(&c.ra)
			if !rok {
				reg_free(&c.ra, lhs_r)
				return 0, .Register_Overflow
			}
			append(&c.code, Instruction{op = .Move, dst = res_r, lhs = lhs_r})
			reg_free(&c.ra, lhs_r)

			jmp_idx := len(c.code)
			jmp_op := Opcode.Jmp_If_False if e.binary_op == .And else Opcode.Jmp_If_True
			append(&c.code, Instruction{op = jmp_op, dst = res_r, lhs = 0, rhs = 0})

			rhs_r, r_err := vmc_compile_expr(c, e.rhs)
			if r_err != .None {
				reg_free(&c.ra, res_r)
				return 0, r_err
			}
			append(&c.code, Instruction{op = .Move, dst = res_r, lhs = rhs_r})
			reg_free(&c.ra, rhs_r)

			skip := len(c.code) - (jmp_idx + 1)
			if skip > int(max(u16)) {
				reg_free(&c.ra, res_r)
				return 0, .Unsupported_Expr
			}
			c.code[jmp_idx].lhs = u8(skip >> 8)
			c.code[jmp_idx].rhs = u8(skip & 0xff)
			return res_r, .None
		}

		lhs_r := vmc_compile_expr(c, e.lhs) or_return
		rhs_r, r_err := vmc_compile_expr(c, e.rhs)
		if r_err != .None {
			reg_free(&c.ra, lhs_r)
			return 0, r_err
		}
		dst, ok := reg_alloc(&c.ra)
		if !ok {
			reg_free(&c.ra, lhs_r)
			reg_free(&c.ra, rhs_r)
			return 0, .Register_Overflow
		}
		op: Opcode
		#partial switch e.binary_op {
		case .Add: op = .Add
		case .Sub: op = .Sub
		case .Mul: op = .Mul
		case .Div: op = .Div
		case .Mod: op = .Mod
		case .Eq:  op = .Eq
		case .Neq: op = .Neq
		case .Lt:  op = .Lt
		case .Lte: op = .Lte
		case .Gt:  op = .Gt
		case .Gte: op = .Gte
		case:
			reg_free(&c.ra, lhs_r)
			reg_free(&c.ra, rhs_r)
			reg_free(&c.ra, dst)
			return 0, .Unsupported_Expr
		}
		append(&c.code, Instruction{op = op, dst = dst, lhs = lhs_r, rhs = rhs_r})
		reg_free(&c.ra, lhs_r)
		reg_free(&c.ra, rhs_r)
		return dst, .None

	case .Range:
		// Evaluates as boolean false/unsupported directly; Range inside Cell_Cmp/Alpha uses Range_Desc.
		return 0, .Unsupported_Expr

	case .In_List:
		if e.extra_span.count == 0 {
			r, ok := reg_alloc(&c.ra)
			if !ok {
				return 0, .Register_Overflow
			}
			if cerr := vmc_emit_load_const(c, r, false); cerr != .None {
				reg_free(&c.ra, r)
				return 0, cerr
			}
			return r, .None
		}
		// Compare e.lhs against each extra expression with short-circuit OR.
		lhs_r := vmc_compile_expr(c, e.lhs) or_return
		res_r, rok := reg_alloc(&c.ra)
		if !rok {
			reg_free(&c.ra, lhs_r)
			return 0, .Register_Overflow
		}
		if cerr := vmc_emit_load_const(c, res_r, false); cerr != .None {
			reg_free(&c.ra, lhs_r)
			reg_free(&c.ra, res_r)
			return 0, cerr
		}
		end_start := len(c.tmp_end_jmps)

		for i in e.extra_span.start ..< e.extra_span.start + e.extra_span.count {
			cand_r, cerr := vmc_compile_expr(c, c.env.ir.extra_exprs[i])
			if cerr != .None {
				resize(&c.tmp_end_jmps, end_start)
				reg_free(&c.ra, lhs_r)
				reg_free(&c.ra, res_r)
				return 0, cerr
			}
			append(&c.code, Instruction{op = .Eq, dst = res_r, lhs = lhs_r, rhs = cand_r})
			reg_free(&c.ra, cand_r)
			append(&c.tmp_end_jmps, len(c.code))
			append(&c.code, Instruction{op = .Jmp_If_True, dst = res_r, lhs = 0, rhs = 0})
		}
		for ji in c.tmp_end_jmps[end_start:] {
			skip := len(c.code) - (ji + 1)
			if skip > int(max(u16)) {
				resize(&c.tmp_end_jmps, end_start)
				reg_free(&c.ra, lhs_r)
				reg_free(&c.ra, res_r)
				return 0, .Unsupported_Expr
			}
			c.code[ji].lhs = u8(skip >> 8)
			c.code[ji].rhs = u8(skip & 0xff)
		}
		resize(&c.tmp_end_jmps, end_start)
		reg_free(&c.ra, lhs_r)
		return res_r, .None

	case .Cell_Cmp:
		return 0, .Unsupported_Expr

	case .Call:
		fname := ir_string(c.env.ir, e.str_id)
		arg_start := e.extra_span.start
		arg_count := e.extra_span.count
		op: Opcode
		want_args: u32 = 1
		switch fname {
		case "lower":
			op = .Str_Lower
		case "upper":
			op = .Str_Upper
		case "len":
			op = .Str_Len
		case "starts_with":
			op = .Str_Starts_With
			want_args = 2
		case "contains":
			op = .Str_Contains
			want_args = 2
		case "abs":
			op = .Math_Abs
		case "min":
			op = .Math_Min
			want_args = 2
		case "max":
			op = .Math_Max
			want_args = 2
		case:
			return 0, .Unsupported_Expr
		}
		if arg_count != want_args {
			return 0, .Unsupported_Expr
		}
		lhs_r := vmc_compile_expr(c, c.env.ir.extra_exprs[arg_start]) or_return
		rhs_r: u8
		if want_args == 2 {
			var_err: Vm_Error
			rhs_r, var_err = vmc_compile_expr(c, c.env.ir.extra_exprs[arg_start + 1])
			if var_err != .None {
				reg_free(&c.ra, lhs_r)
				return 0, var_err
			}
		}
		dst, ok := reg_alloc(&c.ra)
		if !ok {
			reg_free(&c.ra, lhs_r)
			if want_args == 2 {
				reg_free(&c.ra, rhs_r)
			}
			return 0, .Register_Overflow
		}
		append(&c.code, Instruction{op = op, dst = dst, lhs = lhs_r, rhs = rhs_r})
		reg_free(&c.ra, lhs_r)
		if want_args == 2 {
			reg_free(&c.ra, rhs_r)
		}
		return dst, .None
	}
	return 0, .Unsupported_Expr
}

// Initializes a reusable Vm_Compiler backed by `scratch_alloc`.
@(private)
vm_compiler_init_scratch :: proc(c: ^Vm_Compiler, scratch_alloc: mem.Allocator) {
	c^ = Vm_Compiler{
		code          = make([dynamic]Instruction, 0, 16, scratch_alloc),
		consts        = make([dynamic]Value, 0, 8, scratch_alloc),
		field_refs    = make([dynamic]Field_Access_Desc, 0, 8, scratch_alloc),
		decide_calls  = make([dynamic]Decide_Call_Desc, 0, 2, scratch_alloc),
		ranges        = make([dynamic]Range_Desc, 0, 2, scratch_alloc),
		tmp_segs      = make([dynamic]String_Id, 0, 4, scratch_alloc),
		tmp_end_jmps  = make([dynamic]int, 0, 8, scratch_alloc),
		scratch_alloc = scratch_alloc,
	}
}

@(private)
_vm_compiler_free_scratch_subs :: proc(c: ^Vm_Compiler) {
	sub_alloc := c.scratch_alloc if c.scratch_alloc.procedure != nil else context.temp_allocator
	for fr in c.field_refs {
		delete(fr.segments, sub_alloc)
		delete(fr.seg_hashes, sub_alloc)
	}
	for dc in c.decide_calls {
		delete(dc.args, sub_alloc)
	}
	clear(&c.field_refs)
	clear(&c.decide_calls)
}

@(private)
_vm_compiler_reset_for_compile :: proc(c: ^Vm_Compiler, env: ^Vm_Compile_Env, alloc: mem.Allocator) {
	c.env = env
	c.ra = {}
	c.alloc = alloc
	clear(&c.code)
	clear(&c.consts)
	clear(&c.field_refs)
	clear(&c.decide_calls)
	clear(&c.ranges)
	clear(&c.tmp_segs)
	clear(&c.tmp_end_jmps)
}

// Compiles a single Expr_IR into a reusable scratch Vm_Compiler buffer without finalizing output allocations.
@(private)
vm_compile_expr_to_scratch :: proc(
	c: ^Vm_Compiler,
	env: ^Vm_Compile_Env,
	eid: Expr_Id,
) -> (err: Vm_Error) {
	if c == nil || env == nil || env.ir == nil {
		return .Unsupported_Expr
	}
	sub_alloc := c.scratch_alloc if c.scratch_alloc.procedure != nil else context.temp_allocator
	_vm_compiler_reset_for_compile(c, env, sub_alloc)
	defer c.env = nil
	defer if err != .None {
		_vm_compiler_free_scratch_subs(c)
	}

	res_reg := vmc_compile_expr(c, eid) or_return
	append(&c.code, Instruction{op = .Halt, dst = res_reg, lhs = 0, rhs = 0})
	reg_free(&c.ra, res_reg)
	return .None
}

// Compiles a single Expr_IR into a standalone register-recycled Bytecode_Program using a reusable scratch compiler.
@(private)
vm_compile_expr_reusable :: proc(
	c: ^Vm_Compiler,
	env: ^Vm_Compile_Env,
	eid: Expr_Id,
	alloc := context.allocator,
) -> (prog: Bytecode_Program, err: Vm_Error) {
	vm_compile_expr_to_scratch(c, env, eid) or_return
	defer _vm_compiler_free_scratch_subs(c)
	return _finalize_vm_program(c, alloc), .None
}

@(private)
_expr_is_field_matcher :: proc(ir: ^Rulebase_IR, eid: Expr_Id) -> bool {
	if eid == INVALID_EXPR || int(eid) >= len(ir.exprs) {
		return false
	}
	e := ir.exprs[eid]
	#partial switch e.kind {
	case .Cell_Cmp, .Range, .In_List:
		return true
	case .Binary:
		if e.binary_op == .And || e.binary_op == .Or {
			return _expr_is_field_matcher(ir, e.lhs) || _expr_is_field_matcher(ir, e.rhs)
		}
	}
	return false
}

@(private)
_vmc_compile_field_match :: proc(
	c: ^Vm_Compiler,
	field_reg: u8,
	field_type: Type_Kind,
	eid: Expr_Id,
) -> (res_reg: u8, err: Vm_Error) {
	if eid == INVALID_EXPR || int(eid) >= len(c.env.ir.exprs) {
		return 0, .Unsupported_Expr
	}
	e := c.env.ir.exprs[eid]
	#partial switch e.kind {
	case .Wildcard:
		r, rok := reg_alloc(&c.ra)
		if !rok {
			return 0, .Register_Overflow
		}
		if cerr := vmc_emit_load_const(c, r, true); cerr != .None {
			reg_free(&c.ra, r)
			return 0, cerr
		}
		return r, .None

	case .Cell_Cmp:
		op: Opcode
		#partial switch e.binary_op {
		case .Eq:  op = .Eq
		case .Neq: op = .Neq
		case .Lt:  op = .Lt
		case .Lte: op = .Lte
		case .Gt:  op = .Gt
		case .Gte: op = .Gte
		case:
			return 0, .Unsupported_Expr
		}
		rhs_r := vmc_compile_expr(c, e.rhs) or_return
		dst, ok := reg_alloc(&c.ra)
		if !ok {
			reg_free(&c.ra, rhs_r)
			return 0, .Register_Overflow
		}
		append(&c.code, Instruction{op = op, dst = dst, lhs = field_reg, rhs = rhs_r})
		reg_free(&c.ra, rhs_r)
		return dst, .None

	case .Range:
		lo_r := vmc_compile_expr(c, e.lhs) or_return
		res_r, rok := reg_alloc(&c.ra)
		if !rok {
			reg_free(&c.ra, lo_r)
			return 0, .Register_Overflow
		}
		append(&c.code, Instruction{op = .Gte, dst = res_r, lhs = field_reg, rhs = lo_r})
		reg_free(&c.ra, lo_r)

		jmp_idx := len(c.code)
		append(&c.code, Instruction{op = .Jmp_If_False, dst = res_r, lhs = 0, rhs = 0})

		hi_r, hi_err := vmc_compile_expr(c, e.rhs)
		if hi_err != .None {
			reg_free(&c.ra, res_r)
			return 0, hi_err
		}
		hi_op := Opcode.Lte if e.inclusive else Opcode.Lt
		append(&c.code, Instruction{op = hi_op, dst = res_r, lhs = field_reg, rhs = hi_r})
		reg_free(&c.ra, hi_r)

		skip := len(c.code) - (jmp_idx + 1)
		if skip > int(max(u16)) {
			reg_free(&c.ra, res_r)
			return 0, .Unsupported_Expr
		}
		c.code[jmp_idx].lhs = u8(skip >> 8)
		c.code[jmp_idx].rhs = u8(skip & 0xff)
		return res_r, .None

	case .In_List:
		if e.extra_span.count == 0 {
			r, rok := reg_alloc(&c.ra)
			if !rok {
				return 0, .Register_Overflow
			}
			if cerr := vmc_emit_load_const(c, r, false); cerr != .None {
				reg_free(&c.ra, r)
				return 0, cerr
			}
			return r, .None
		}
		res_r, rok := reg_alloc(&c.ra)
		if !rok {
			return 0, .Register_Overflow
		}
		if cerr := vmc_emit_load_const(c, res_r, false); cerr != .None {
			reg_free(&c.ra, res_r)
			return 0, cerr
		}
		end_start := len(c.tmp_end_jmps)
		for i in e.extra_span.start ..< e.extra_span.start + e.extra_span.count {
			cand_res, cerr := _vmc_compile_field_match(c, field_reg, field_type, c.env.ir.extra_exprs[i])
			if cerr != .None {
				resize(&c.tmp_end_jmps, end_start)
				reg_free(&c.ra, res_r)
				return 0, cerr
			}
			append(&c.code, Instruction{op = .Move, dst = res_r, lhs = cand_res})
			reg_free(&c.ra, cand_res)
			append(&c.tmp_end_jmps, len(c.code))
			append(&c.code, Instruction{op = .Jmp_If_True, dst = res_r, lhs = 0, rhs = 0})
		}
		for ji in c.tmp_end_jmps[end_start:] {
			skip := len(c.code) - (ji + 1)
			if skip > int(max(u16)) {
				resize(&c.tmp_end_jmps, end_start)
				reg_free(&c.ra, res_r)
				return 0, .Unsupported_Expr
			}
			c.code[ji].lhs = u8(skip >> 8)
			c.code[ji].rhs = u8(skip & 0xff)
		}
		resize(&c.tmp_end_jmps, end_start)
		return res_r, .None

	case .Binary:
		if (e.binary_op == .And || e.binary_op == .Or) && (field_type != .Bool || _expr_is_field_matcher(c.env.ir, eid)) {
			res_r := _vmc_compile_field_match(c, field_reg, field_type, e.lhs) or_return
			jmp_idx := len(c.code)
			jmp_op := Opcode.Jmp_If_False if e.binary_op == .And else Opcode.Jmp_If_True
			append(&c.code, Instruction{op = jmp_op, dst = res_r, lhs = 0, rhs = 0})

			rhs_r, r_err := _vmc_compile_field_match(c, field_reg, field_type, e.rhs)
			if r_err != .None {
				reg_free(&c.ra, res_r)
				return 0, r_err
			}
			append(&c.code, Instruction{op = .Move, dst = res_r, lhs = rhs_r})
			reg_free(&c.ra, rhs_r)

			skip := len(c.code) - (jmp_idx + 1)
			if skip > int(max(u16)) {
				reg_free(&c.ra, res_r)
				return 0, .Unsupported_Expr
			}
			c.code[jmp_idx].lhs = u8(skip >> 8)
			c.code[jmp_idx].rhs = u8(skip & 0xff)
			return res_r, .None
		}
	}

	rhs_r := vmc_compile_expr(c, eid) or_return
	dst, ok := reg_alloc(&c.ra)
	if !ok {
		reg_free(&c.ra, rhs_r)
		return 0, .Register_Overflow
	}
	append(&c.code, Instruction{op = .Eq, dst = dst, lhs = field_reg, rhs = rhs_r})
	reg_free(&c.ra, rhs_r)
	return dst, .None
}

// Compiles a residual pattern field constraint against `fact_slot`.`field_name` into scratch bytecode.
@(private)
vm_compile_field_residual_to_scratch :: proc(
	c: ^Vm_Compiler,
	env: ^Vm_Compile_Env,
	fact_slot: u8,
	field_idx: i16,
	field_name: String_Id,
	field_type: Type_Kind,
	eid: Expr_Id,
) -> (err: Vm_Error) {
	if c == nil || env == nil || env.ir == nil {
		return .Unsupported_Expr
	}
	sub_alloc := c.scratch_alloc if c.scratch_alloc.procedure != nil else context.temp_allocator
	_vm_compiler_reset_for_compile(c, env, sub_alloc)
	defer c.env = nil
	defer if err != .None {
		_vm_compiler_free_scratch_subs(c)
	}

	if len(c.field_refs) > int(max(u16)) {
		return .Unsupported_Expr
	}
	fname_str := ir_string(env.ir, field_name)
	str_segs := make([]string, 1, sub_alloc)
	str_segs[0] = fname_str
	seg_hashes := make([]Prehashed_Key, 1, sub_alloc)
	seg_hashes[0] = prehashed_key_make(fname_str)
	ref_idx := u16(len(c.field_refs))
	append(&c.field_refs, Field_Access_Desc{
		fact_slot     = fact_slot,
		field_idx     = field_idx,
		segments      = str_segs,
		seg_hashes    = seg_hashes,
		expected_type = field_type,
	})
	field_reg, rok := reg_alloc(&c.ra)
	if !rok {
		return .Register_Overflow
	}
	append(&c.code, Instruction{
		op  = .Load_Field,
		dst = field_reg,
		lhs = u8(ref_idx >> 8),
		rhs = u8(ref_idx & 0xff),
	})

	res_reg, cerr := _vmc_compile_field_match(c, field_reg, field_type, eid)
	reg_free(&c.ra, field_reg)
	if cerr != .None {
		return cerr
	}
	append(&c.code, Instruction{op = .Halt, dst = res_reg, lhs = 0, rhs = 0})
	reg_free(&c.ra, res_reg)
	return .None
}

// Compiles a single Expr_IR into a standalone register-recycled Bytecode_Program ending with .Halt.
vm_compile_expr :: proc(
	env: ^Vm_Compile_Env,
	eid: Expr_Id,
	alloc := context.allocator,
) -> (prog: Bytecode_Program, err: Vm_Error) {
	if env == nil || env.ir == nil {
		return {}, .Unsupported_Expr
	}
	c: Vm_Compiler
	vm_compiler_init_scratch(&c, context.temp_allocator)
	return vm_compile_expr_reusable(&c, env, eid, alloc)
}

// Compiles a `decide` clause into a reusable scratch Vm_Compiler buffer without finalizing output allocations.
@(private)
vm_compile_decide_to_scratch :: proc(
	c: ^Vm_Compiler,
	env: ^Vm_Compile_Env,
	table_name: String_Id,
	args: []Field_Binding_IR,
	decide_slot: u8,
) -> (err: Vm_Error) {
	if c == nil || env == nil || env.ir == nil {
		return .Unsupported_Expr
	}
	sub_alloc := c.scratch_alloc if c.scratch_alloc.procedure != nil else context.temp_allocator
	_vm_compiler_reset_for_compile(c, env, sub_alloc)
	defer c.env = nil
	defer if err != .None {
		_vm_compiler_free_scratch_subs(c)
	}

	tidx, tok := vmc_find_table(c, table_name)
	if !tok || int(tidx) >= len(env.ir.tables) {
		return .Unknown_Table
	}
	tbl := env.ir.tables[tidx]

	arg_specs := make([]Decide_Arg_Spec, len(args), sub_alloc)
	for fb, i in args {
		col_idx, cok := find_table_col_idx(tbl.inputs, fb.name)
		if !cok || col_idx > int(max(u8)) {
			for j := 0; j < i; j += 1 {
				reg_free(&c.ra, arg_specs[j].reg)
			}
			delete(arg_specs, sub_alloc)
			return .Missing_Field if !cok else .Unsupported_Expr
		}
		r, r_err := vmc_compile_expr(c, fb.expr)
		if r_err != .None {
			for j := 0; j < i; j += 1 {
				reg_free(&c.ra, arg_specs[j].reg)
			}
			delete(arg_specs, sub_alloc)
			return r_err
		}
		arg_specs[i] = Decide_Arg_Spec{
			col_idx = u8(col_idx),
			reg     = r,
		}
	}

	if len(c.decide_calls) > int(max(u8)) {
		for spec in arg_specs {
			reg_free(&c.ra, spec.reg)
		}
		delete(arg_specs, sub_alloc)
		return .Unsupported_Expr
	}
	desc_idx := u8(len(c.decide_calls))
	append(&c.decide_calls, Decide_Call_Desc{
		table_idx   = tidx,
		result_slot = decide_slot,
		args        = arg_specs,
	})

	out_reg, rok := reg_alloc(&c.ra)
	if !rok {
		return .Register_Overflow
	}
	append(&c.code, Instruction{
		op  = .Decide_Call,
		dst = out_reg,
		lhs = desc_idx,
		rhs = decide_slot,
	})
	for a in arg_specs {
		reg_free(&c.ra, a.reg)
	}
	append(&c.code, Instruction{op = .Halt, dst = out_reg, lhs = 0, rhs = 0})
	reg_free(&c.ra, out_reg)
	return .None
}

// Compiles a `decide table_name(col: expr, ...)` clause using a reusable scratch compiler.
@(private)
vm_compile_decide_reusable :: proc(
	c: ^Vm_Compiler,
	env: ^Vm_Compile_Env,
	table_name: String_Id,
	args: []Field_Binding_IR,
	decide_slot: u8,
	alloc := context.allocator,
) -> (prog: Bytecode_Program, err: Vm_Error) {
	vm_compile_decide_to_scratch(c, env, table_name, args, decide_slot) or_return
	defer _vm_compiler_free_scratch_subs(c)
	return _finalize_vm_program(c, alloc), .None
}

// Compiles a `decide table_name(col: expr, ...)` clause into bytecode storing result into `decide_slot`.
vm_compile_decide :: proc(
	env: ^Vm_Compile_Env,
	table_name: String_Id,
	args: []Field_Binding_IR,
	decide_slot: u8,
	alloc := context.allocator,
) -> (prog: Bytecode_Program, err: Vm_Error) {
	if env == nil || env.ir == nil {
		return {}, .Unsupported_Expr
	}
	c: Vm_Compiler
	vm_compiler_init_scratch(&c, context.temp_allocator)
	return vm_compile_decide_reusable(&c, env, table_name, args, decide_slot, alloc)
}

@(private)
_finalize_vm_program :: proc(c: ^Vm_Compiler, dst_alloc: mem.Allocator) -> Bytecode_Program {
	code := make([]Instruction, len(c.code), dst_alloc)
	copy(code, c.code[:])

	consts: []Value
	if len(c.consts) > 0 {
		consts = make([]Value, len(c.consts), dst_alloc)
		copy(consts, c.consts[:])
	}

	field_refs: []Field_Access_Desc
	if len(c.field_refs) > 0 {
		field_refs = make([]Field_Access_Desc, len(c.field_refs), dst_alloc)
		for fr, i in c.field_refs {
			segs_cp: []string
			if len(fr.segments) > 0 {
				segs_cp = make([]string, len(fr.segments), dst_alloc)
				copy(segs_cp, fr.segments)
			}
			hashes_cp: []Prehashed_Key
			if len(fr.seg_hashes) > 0 {
				hashes_cp = make([]Prehashed_Key, len(fr.seg_hashes), dst_alloc)
				copy(hashes_cp, fr.seg_hashes)
			}
			field_refs[i] = Field_Access_Desc{
				fact_slot     = fr.fact_slot,
				field_idx     = fr.field_idx,
				segments      = segs_cp,
				seg_hashes    = hashes_cp,
				expected_type = fr.expected_type,
			}
		}
	}

	decide_calls: []Decide_Call_Desc
	if len(c.decide_calls) > 0 {
		decide_calls = make([]Decide_Call_Desc, len(c.decide_calls), dst_alloc)
		for dc, i in c.decide_calls {
			args_cp: []Decide_Arg_Spec
			if len(dc.args) > 0 {
				args_cp = make([]Decide_Arg_Spec, len(dc.args), dst_alloc)
				copy(args_cp, dc.args)
			}
			decide_calls[i] = Decide_Call_Desc{
				table_idx   = dc.table_idx,
				result_slot = dc.result_slot,
				args        = args_cp,
			}
		}
	}

	ranges: []Range_Desc
	if len(c.ranges) > 0 {
		ranges = make([]Range_Desc, len(c.ranges), dst_alloc)
		copy(ranges, c.ranges[:])
	}

	return Bytecode_Program{
		code         = code,
		consts       = consts,
		field_refs   = field_refs,
		decide_calls = decide_calls,
		ranges       = ranges,
		max_regs     = c.ra.max_used,
		allocator    = dst_alloc,
	}
}
