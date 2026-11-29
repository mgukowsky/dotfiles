// Debuggee for the dap_memory tests. Tests locate lines by searching for their text, so edits are
// fine as long as the searched-for snippets (see test_*.lua) stay unique.
trait Animal {
    fn say_hi(&self);
}

struct Dog {
    age: u32,
}

impl Animal for Dog {
    fn say_hi(&self) {
        println!("woof {}", self.age)
    }
}

struct Cat {
    lives: u64,
    name: &'static str,
}

impl Animal for Cat {
    fn say_hi(&self) {
        println!("meow {} {}", self.lives, self.name)
    }
}

static GREETING: &str = "Hello, memory!";
static mut COUNTER: u64 = 0xdeadbeef;

fn speak(animal: &dyn Animal) {
    unsafe { COUNTER += 1 };
    animal.say_hi()
}

fn main() {
    let cat = Cat { lives: 9, name: "Tom" };
    let dog = Dog { age: 3 };
    let nums: [u32; 8] = [1, 2, 3, 4, 0x41424344, 6, 7, 8];
    let s = String::from(GREETING);
    let fptr: fn(&dyn Animal) = speak;

    let anim = &cat as &dyn Animal;
    speak(anim);
    speak(&dog);
    fptr(&dog);
    println!("{} {:?}", s, nums);
}
