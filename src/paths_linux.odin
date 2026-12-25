package lokec

// Case tells two names apart, and an entry has one name, so each is as written.
stored_name :: proc(dir, name: string) -> string { return name }

expand_short_names :: proc(path: string) -> string { return path }
