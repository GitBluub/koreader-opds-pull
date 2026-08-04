-- KOReader plugins run under LuaJIT with a set of injected globals.
std = "luajit"
max_line_length = false
globals = {
    "G_reader_settings",
}
read_globals = {
    "require",
}
