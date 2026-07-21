# Str
## C str
>Redis 字符串的实现包含在 sds.c 中（ sds 代表 Simple Dynamic Strings）。该实现可作为独立库在 https://github.com/antirez/sds 获取。

>The C structure sdshdr declared in sds.h represents a Redis string:
>sds.h 中声明的 C 结构体 sdshdr 表示一个 Redis 字符串：
```c
struct sdshdr {
    long len;
    long free;
    char buf[];
};
```
