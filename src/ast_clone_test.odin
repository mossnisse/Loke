package lokec

import "core:reflect"
import "core:strings"
import "core:testing"

// `ast_clone.odin` copies written syntax and drops what the checker fills in. A
// field added to a node is dropped from every clone unless it is copied there
// (compiler-architecture.md "How to make a compiler change"), and nothing else
// notices, so every field is classified here and a new one fails until it is.
@(private = "file")
Clone_Split :: struct {
	type:            typeid,
	copied, dropped: string,
}

@(test)
ast_clone_classifies_every_node_field :: proc(t: ^testing.T) {
	split := []Clone_Split {
		// A node's `base` is classified once, here.
		{Expr_Base, "span has_error", "type denoted_type const_value resolution value_category addressable assignable immutable erased_from view_from splat_from widened_from copied_as extended returned default_copy"},
		{Node_Base, "span has_error attributes", ""},

		{Expr_Error, "", ""},
		{Expr_Literal, "kind text", ""},
		{Expr_Ident, "name name_id", "symbol return_uses returned_last"},
		{Expr_Selector, "operand name", "variant_union variant_index synchronized receiver_checked"},
		{Expr_Index, "operand indices", "bound map_inserts"},
		{Expr_Slice, "operand lo hi mutable", "bound"},
		{Expr_Call, "callee args", "bound bound_order operation adapter_peeled overload_members group qualified is_variadic variadic_slot variadic_forwards variadic_pack dispatch"},
		{Expr_Postfix, "op op_span operand failure", "borrows boxed failure_exit failure_maps"},
		{Expr_Propagated_Error, "", "owner"},
		{Expr_Unary, "op op_span mutable operand", ""},
		{Expr_Binary, "op op_span lhs rhs", "negated swapped right_first"},
		{Expr_Range, "op op_span lo hi", ""},
		{Expr_Or_Else, "value fallback exit", "borrows fallback_clone"},
		{Expr_Cond, "then cond otherwise", "then_clone else_clone"},
		{Expr_Move, "value", "implicit"},
		{Expr_Composite, "type_expr elements capture", "field_indices slot_ends element_clones backing via"},
		{Expr_Proc, "signature where_clauses body bodiless body_failed grows", "hoisted symbol drop_flag_count generic_instance"},
		{Expr_Proc_Group, "names", ""},
		{Expr_Operator, "symbol symbol_span hook value", ""},
		{Type_Pointer, "mutable elem", ""},
		{Type_C_Pointer, "elem", ""},
		{Type_Slice, "mutable elem", ""},
		{Type_Dynamic_Array, "elem", ""},
		{Type_Array, "length elem", ""},
		{Type_Map, "key value", ""},
		{Type_Distinct, "elem", ""},
		{Type_Dyn, "mutable interface_expr", ""},
		{Type_Type, "", ""},
		{Type_Poly, "name", ""},
		{Type_Proc, "convention params result", ""},
		{Type_Record, "kind move_only generic_params attributes where_clauses body_lo fields variants", ""},
		{Type_Anon_Record, "fields", ""},
		{Type_Anon_Union, "variants", ""},
		{Type_Enum, "backing fields", ""},
		{Type_Interface, "generic_params where_clauses requirements", ""},

		{Block, "stmts", ""},
		{Decl, "kind names duration declared_type via values top_level in_foreign_block", "symbols value_clones destructure sig_state check_state check_failed operator_queued"},
		{Stmt_Error, "partial", ""},
		{Stmt_Expr, "exprs", ""},
		{Stmt_Assign, "op op_span lhs rhs", "rhs_clones destination_live destructure operator operator_direct concat setters prepared preparations lowered lowered_inline"},
		{Stmt_If, "init cond then otherwise", ""},
		{Stmt_For, "init cond post body condition_only", ""},
		{Stmt_Foreach, "bindings iterable body", "kind reversed indexings element_type item_type borrows count iterator_type iter_symbol next_symbol expansion adapted"},
		{Stmt_When, "cond then otherwise", "resolved selected"},
		{Stmt_Switch, "init subject cases written", "kind exhaustive arm_expected"},
		{Stmt_Defer, "stmt on_failure", ""},
		{Stmt_Return, "value", ""},
		{Stmt_Branch, "kind", ""},
		{Stmt_Parallel, "keyword executor body", "lowered scope spawns"},
		{Stmt_Spawn, "keyword result call", "task"},

		{Item_Error, "", ""},
		{Item_Import, "alias path", "bound"},
		{Item_Foreign_Import, "name path path_written", ""},
		{Item_Foreign_Block, "library members", "declared"},
		// `kind` is filled in by the checker, but an instance reads its template's.
		{Item_Impl, "kind type members", "subject declared declaring on_shell applies template applies_from"},
		{Item_Delegate, "symbols", ""},
		{Item_When, "cond then otherwise", "state"},
		{Item_Block, "items", ""},
		{Item_Static_Assert, "call", ""},

		// The parts cloned by their own helpers.
		{Attribute, "span path value", ""},
		{Argument, "span name mode value written", "checked"},
		{Element, "span key place value", ""},
		{Capture_Literal, "procedure entries clause_span", "record method"},
		{Capture_Entry, "span mode name value", "binding"},
		{Parameter, "span attributes names mode type default", "symbols"},
		{Result, "span is_inout type diverges", ""},
		{Field, "span attributes names type", "symbols"},
		{Variant, "span name type", ""},
		{Enum_Field, "span name value", "symbol"},
		{Generic_Param, "span names type", "symbols"},
		{Binding_Group, "span names is_inout type", "symbols"},
		{Requirement, "span kind bindings expr result_inout result name slot_type", ""},
		{Switch_Case, "span values stmts binding binding_ref fields", "binding_symbol binding_type variant_indices expanded descriptor arm"},
		{Case_Field, "name is_ref", "slot type symbol"},
		{Return_Value, "span is_inout expr", "clone_on_return"},
		{Foreach_Binding, "name is_static is_ref group", "symbol"},
	}

	listed := make(map[typeid]bool, context.temp_allocator)
	for entry in split {
		listed[entry.type] = true
		classified := make(map[string]int, context.temp_allocator)
		for name in strings.fields(entry.copied, context.temp_allocator) {
			classified[name] += 1
		}
		for name in strings.fields(entry.dropped, context.temp_allocator) {
			classified[name] += 1
		}
		for name in reflect.struct_field_names(entry.type) {
			if name == "base" {
				continue
			}
			count := classified[name]
			testing.expectf(
				t, count == 1, "%v.%s is %s", entry.type, name,
				count == 0 ? "neither copied nor dropped; copy it in ast_clone.odin if it is written syntax, and classify it here" : "both copied and dropped",
			)
			delete_key(&classified, name)
		}
		for name in classified {
			testing.expectf(t, false, "%v.%s is classified but is no longer a field", entry.type, name)
		}
	}

	// Every node is classified, not only the ones listed when this was written.
	for tree in ([]typeid{Expr, Stmt, Item}) {
		for variant in reflect.type_info_base(type_info_of(tree)).variant.(reflect.Type_Info_Union).variants {
			node := variant.variant.(reflect.Type_Info_Pointer).elem.id
			testing.expectf(t, listed[node], "%v, a %v node, is not classified", node, tree)
		}
	}
}
