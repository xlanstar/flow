// The second MAIN pass binds only what the first saved, not MAIN, so MAIN's memory may hold its output.
//!HOOK MAIN
//!BIND HOOKED
//!SAVE SWAPPED
//!DESC swap red and blue
vec4 hook() {
    return HOOKED_tex(HOOKED_pos).bgra;
}

//!HOOK MAIN
//!BIND SWAPPED
//!DESC halve red of the saved picture
vec4 hook() {
    return SWAPPED_tex(SWAPPED_pos) * vec4(0.5, 1.0, 1.0, 1.0);
}
