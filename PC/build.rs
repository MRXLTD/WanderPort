fn main() {
    #[cfg(windows)]
    {
        let mut res = winresource::WindowsResource::new();
        res.set_icon("icon.ico");
        res.set("ProductName", "WanderPort PC");
        res.set("FileDescription", "WanderPort PC");
        res.compile().unwrap();
    }
}
