# App 测试，按块分开放

`node tests/ios.mjs` 会把这个目录里的 `*.mjs` 一起跑。每份导出一个函数：

```js
export default ({ ROOT, read, code, cut, ok, swift }) => {
  // read(f)：ios/ 下的源码；code(f)：去掉整行注释的；cut(源码, 开头那几个字)：原样剪出一个函数 / 类型
  ok(条件, '说明');
  // 要真的跑的：[单独能编的文件（几个写成数组）或 null, 测试代码（same(a, b, "说明")、ok(条件, "说明")）, 替身和剪下来的代码,
  //   那几个文件要用到的类型（放在最外层，可以不写）]
  swift.push([null, `same(加(1, 2), 3, "一加二")`, cut(code('Cuven/Core/某.swift'), 'static func 加(')]);
};
```
