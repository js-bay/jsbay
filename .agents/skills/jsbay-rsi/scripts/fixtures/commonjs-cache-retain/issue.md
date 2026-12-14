# Issue

After a successful CommonJS load, clearing the cache, and retrying a module that fails to compile, the host still retains a reference to the completed module wrapper. Repeating this sequence can grow native memory even though the cache is empty. Reproduce the behavior with the included test package and correct the reference lifecycle without changing the public API.
