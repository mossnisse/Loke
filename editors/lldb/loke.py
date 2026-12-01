"""lldb formatters for the debug information `lokec -g` writes.

Load them into lldb with

    command script import <loke>/editors/lldb/loke.py

or put that line in ~/.lldbinit. They are the counterpart of the natvis rules a
Windows `-g` build carries in its PDB, and read the same names the compiler
gives its types there (src/emit_llvm_debug.odin):

- `string$` and `string_view$`: the text, of `len` bytes from `data`.
- `[]T` and `[dynamic]T`: the elements, and the length (and capacity).
- `map$<n>`: the entries, read from the runtime's table
  (runtime/loke_rt.h `loke_rt_map_table_v1`) with the typedefs
  `map$<n>$key` and `map$<n>$value`.
- `dyn$<n>`: the value the view points at, typed by the witness table its
  `witness` names: the global `witness$<k>` at that address, whose type is
  `witness$<k>$type`.
- A union, recognized by its `<name>$payload` member: the active variant,
  named by the `<name>$variant` enumeration, which is the tag's type, or for a
  niche union, which stores no tag, a type of its own.

Nothing here is generated per program, so one file serves every build.
"""

import lldb

# The most a summary shows of a string, and the most elements or entries a
# value lists, so a corrupt length cannot hang the debugger.
TEXT_LIMIT = 1024
CHILD_LIMIT = 100000

# runtime/loke_rt.h `LOKE_RT_MAP_OCCUPIED`.
MAP_OCCUPIED = 2


def _read(valobj, address, size):
    if size <= 0:
        return b""
    error = lldb.SBError()
    data = valobj.GetProcess().ReadMemory(address, size, error)
    return data if error.Success() else None


def _quote(raw):
    """The bytes as a quoted literal: UTF-8 shown as text, the rest escaped."""
    named = {"\\": "\\\\", '"': '\\"', "\n": "\\n", "\r": "\\r", "\t": "\\t", "\0": "\\0"}
    out = []
    for char in raw.decode("utf-8", "surrogateescape"):
        code = ord(char)
        if char in named:
            out.append(named[char])
        elif 0xDC80 <= code <= 0xDCFF:
            out.append("\\x%02x" % (code - 0xDC00))
        elif code < 0x20 or code == 0x7F:
            out.append("\\x%02x" % code)
        else:
            out.append(char)
    return '"' + "".join(out) + '"'


def _member(valobj, name):
    return valobj.GetNonSyntheticValue().GetChildMemberWithName(name)


def _length(valobj, name="len"):
    return max(0, _member(valobj, name).GetValueAsSigned(0))


def string_summary(valobj, internal_dict):
    length = _length(valobj)
    data = _member(valobj, "data").GetValueAsUnsigned(0)
    if length == 0:
        return '""'
    if data == 0:
        return "<invalid: no data, len=%d>" % length
    raw = _read(valobj, data, min(length, TEXT_LIMIT))
    if raw is None:
        return "<unreadable>"
    return _quote(raw) + ("..." if length > TEXT_LIMIT else "")


def _value_text(value):
    """What a debugger shows for a value on one line, if anything."""
    return value.GetSummary() or value.GetValue()


def _one_line(value, depth=0):
    """A value on one line, a record as its fields: `(a = 3, b = 4)`."""
    text = _value_text(value)
    if text is not None:
        return text
    if depth == 3:
        return "(...)"
    count = value.GetNumChildren()
    fields = []
    for index in range(min(count, 8)):
        child = value.GetChildAtIndex(index)
        fields.append("%s = %s" % (child.GetName(), _one_line(child, depth + 1)))
    return "(%s%s)" % (", ".join(fields), ", ..." if count > 8 else "")


def _formatted(value):
    """The value as its formatters show it: a child read from an unformatted
    parent is unformatted too."""
    synthetic = value.GetSyntheticValue()
    return synthetic if synthetic.IsValid() else value


def _expands(value):
    """Whether a value is shown with its children: an aggregate, unless its
    summary shows all of it, as a string's does."""
    if value.GetValue() is not None:
        return False
    summary = value.GetTypeSummary()
    return not (summary.IsValid() and summary.GetOptions() & lldb.eTypeOptionHideChildren)


class SequenceProvider:
    """A slice's or dynamic array's elements."""

    def __init__(self, valobj, internal_dict):
        self.valobj = valobj
        self.update()

    def update(self):
        data = self.valobj.GetChildMemberWithName("data")
        self.address = data.GetValueAsUnsigned(0)
        self.element = data.GetType().GetPointeeType()
        self.count = 0 if self.address == 0 else min(_length(self.valobj), CHILD_LIMIT)
        return False

    def has_children(self):
        return True

    def num_children(self, max_count=None):
        return self.count

    def get_child_index(self, name):
        try:
            return int(name.strip("[]"))
        except ValueError:
            return -1

    def get_child_at_index(self, index):
        if not 0 <= index < self.count:
            return None
        address = self.address + index * self.element.GetByteSize()
        return self.valobj.CreateValueFromAddress("[%d]" % index, address, self.element)


def sequence_summary(valobj, internal_dict):
    capacity = _member(valobj, "cap")
    if capacity.IsValid():
        return "len=%d cap=%d" % (_length(valobj), _length(valobj, "cap"))
    return "len=%d" % _length(valobj)


class MapProvider:
    """A map's entries, each named by its key, in the table's slot order."""

    def __init__(self, valobj, internal_dict):
        self.valobj = valobj
        self.update()

    def update(self):
        self.entries = []
        table = self.valobj.GetChildMemberWithName("table")
        address = table.GetValueAsUnsigned(0)
        # Canonical, since a map held in another is typed by that map's
        # `$value` typedef.
        name = self.valobj.GetType().GetCanonicalType().GetName()
        target = self.valobj.GetTarget()
        self.key = target.FindFirstType(name + "$key")
        self.value = target.FindFirstType(name + "$value")
        if address == 0 or not self.key.IsValid() or not self.value.IsValid():
            return False
        header = table.Dereference()
        slots = header.GetChildMemberWithName("slot_count").GetValueAsSigned(0)
        keys = header.GetChildMemberWithName("keys_offset").GetValueAsUnsigned(0)
        values = header.GetChildMemberWithName("values_offset").GetValueAsUnsigned(0)
        # The control bytes follow the header.
        controls = _read(self.valobj, address + table.GetType().GetPointeeType().GetByteSize(), min(slots, 1 << 24))
        if controls is None:
            return False
        live = min(_length(self.valobj), CHILD_LIMIT)
        for slot, control in enumerate(controls):
            if len(self.entries) == live:
                break
            if control == MAP_OCCUPIED:
                self.entries.append(
                    (address + keys + slot * self.key.GetByteSize(), address + values + slot * self.value.GetByteSize())
                )
        self.names = None
        return False

    def has_children(self):
        return True

    def num_children(self, max_count=None):
        return len(self.entries)

    def _name(self, index):
        key = self.valobj.CreateValueFromAddress("key", self.entries[index][0], self.key)
        return "[%s]" % _one_line(key)

    def get_child_index(self, name):
        if self.names is None:
            self.names = [self._name(index) for index in range(len(self.entries))]
        return self.names.index(name) if name in self.names else -1

    def get_child_at_index(self, index):
        if not 0 <= index < len(self.entries):
            return None
        return self.valobj.CreateValueFromAddress(self._name(index), self.entries[index][1], self.value)


def map_summary(valobj, internal_dict):
    return "len=%d" % _length(valobj)


def _witness_types(target):
    """Each witness table's address, and the type of the value its views point at."""
    found = {}
    globals_ = target.FindGlobalVariables(r"^witness\$[0-9]+$", CHILD_LIMIT, lldb.eMatchTypeRegex)
    for index in range(globals_.GetSize()):
        variable = globals_.GetValueAtIndex(index)
        concrete = target.FindFirstType(variable.GetName() + "$type")
        address = variable.GetLoadAddress()
        if concrete.IsValid() and address != lldb.LLDB_INVALID_ADDRESS:
            found[address] = concrete
    return found


class DynProvider:
    """The value a `dyn` view points at, as its own type."""

    def __init__(self, valobj, internal_dict):
        self.valobj = valobj
        self.update()

    def update(self):
        self.pointee = None
        data = self.valobj.GetChildMemberWithName("data").GetValueAsUnsigned(0)
        witness = self.valobj.GetChildMemberWithName("witness").GetValueAsUnsigned(0)
        if data != 0:
            concrete = _witness_types(self.valobj.GetTarget()).get(witness)
            if concrete is not None:
                self.pointee = _formatted(self.valobj.CreateValueFromAddress("*data", data, concrete))
        return False

    def has_children(self):
        return True

    def _shown(self):
        return self.pointee if self.pointee is not None else self.valobj

    def num_children(self, max_count=None):
        return self._shown().GetNumChildren()

    def get_child_index(self, name):
        return self._shown().GetIndexOfChildWithName(name)

    def get_child_at_index(self, index):
        return self._shown().GetChildAtIndex(index)


def dyn_summary(valobj, internal_dict):
    raw = valobj.GetNonSyntheticValue()
    if raw.GetChildMemberWithName("data").GetValueAsUnsigned(0) == 0:
        return "nil"
    provider = DynProvider(raw, internal_dict)
    if provider.pointee is None:
        return None
    text = _value_text(provider.pointee)
    name = provider.pointee.GetType().GetCanonicalType().GetName()
    return "%s(%s)" % (name, text) if text is not None else name


def is_union(sbtype, internal_dict):
    sbtype = sbtype.GetCanonicalType()
    if sbtype.GetTypeClass() != lldb.eTypeClassStruct or sbtype.GetNumberOfFields() == 0:
        return False
    payload = sbtype.GetFieldAtIndex(0)
    return payload.GetName() == "payload" and (payload.GetType().GetName() or "").endswith("$payload")


def _active_variant(valobj):
    """The active variant's name and its payload member, or None for a payload-less one."""
    payload = _member(valobj, "payload")
    tag = _member(valobj, "tag")
    if tag.IsValid():
        variants = tag.GetType()
        index = tag.GetValueAsUnsigned(0)
    else:
        # A niche union: the payload's one sized member is the reference
        # variant, and a null word the other.
        variants = valobj.GetTarget().FindFirstType(payload.GetType().GetName()[: -len("$payload")] + "$variant")
        error = lldb.SBError()
        word = payload.GetData().GetUnsignedInt64(error, 0)
        reference = [payload.GetChildAtIndex(i) for i in range(payload.GetNumChildren())]
        reference = [member.GetName() for member in reference if member.GetByteSize() > 0]
        if not error.Success() or len(reference) != 1:
            return None, None
        members = variants.GetEnumMembers()
        names = [members.GetTypeEnumMemberAtIndex(i).GetName() for i in range(members.GetSize())]
        if reference[0] not in names:
            return None, None
        index = names.index(reference[0]) if word != 0 else 1 - names.index(reference[0])
    members = variants.GetEnumMembers()
    for i in range(members.GetSize()):
        member = members.GetTypeEnumMemberAtIndex(i)
        if member.GetValueAsUnsigned() == index:
            value = payload.GetChildMemberWithName(member.GetName())
            return member.GetName(), value if value.IsValid() else None
    return None, None


class UnionProvider:
    """The active variant's payload, when it is shown expanded."""

    def __init__(self, valobj, internal_dict):
        self.valobj = valobj
        self.update()

    def update(self):
        self.shown = None
        _, value = _active_variant(self.valobj)
        if value is not None and _expands(value):
            self.shown = _formatted(value)
        return False

    def has_children(self):
        return self.shown is not None

    def num_children(self, max_count=None):
        return 0 if self.shown is None else self.shown.GetNumChildren()

    def get_child_index(self, name):
        return -1 if self.shown is None else self.shown.GetIndexOfChildWithName(name)

    def get_child_at_index(self, index):
        return None if self.shown is None else self.shown.GetChildAtIndex(index)


def union_summary(valobj, internal_dict):
    name, value = _active_variant(valobj.GetNonSyntheticValue())
    if name is None:
        return None
    text = _value_text(value) if value is not None else None
    return "%s(%s)" % (name, text) if text is not None else name


def __lldb_init_module(debugger, internal_dict):
    module = __name__
    category = debugger.CreateCategory("loke")
    # Cascading, so a typedef of a type, such as `map$<n>$key`, is shown as
    # the type is.
    cascade = lldb.eTypeOptionCascade

    def summary(pattern, function, options=cascade):
        category.AddTypeSummary(
            lldb.SBTypeNameSpecifier(pattern, True),
            lldb.SBTypeSummary.CreateWithFunctionName("%s.%s" % (module, function), options),
        )

    def synthetic(pattern, provider):
        category.AddTypeSynthetic(
            lldb.SBTypeNameSpecifier(pattern, True),
            lldb.SBTypeSynthetic.CreateWithClassName("%s.%s" % (module, provider), cascade),
        )

    summary(r"^string(_view)?\$$", "string_summary", cascade | lldb.eTypeOptionHideChildren)
    # Not a fixed array of them, which lldb names `[dynamic]int[2]`, nor a
    # pointer or reference to one: no Loke type name ends in `]`, `*` or `&`.
    # lldb's regular expressions are POSIX extended ones, without lookahead.
    sequence = r"^\[(dynamic)?\].*[^]*&]$"
    summary(sequence, "sequence_summary")
    synthetic(sequence, "SequenceProvider")
    summary(r"^map\$[0-9]+$", "map_summary")
    synthetic(r"^map\$[0-9]+$", "MapProvider")
    summary(r"^dyn\$[0-9]+$", "dyn_summary")
    synthetic(r"^dyn\$[0-9]+$", "DynProvider")
    # Matching a type by a callback needs LLDB 16.
    if hasattr(lldb, "eFormatterMatchCallback"):
        union = lldb.SBTypeNameSpecifier("%s.is_union" % module, lldb.eFormatterMatchCallback)
        category.AddTypeSummary(
            union, lldb.SBTypeSummary.CreateWithFunctionName("%s.union_summary" % module, cascade)
        )
        category.AddTypeSynthetic(
            union, lldb.SBTypeSynthetic.CreateWithClassName("%s.UnionProvider" % module, cascade)
        )
    category.SetEnabled(True)
