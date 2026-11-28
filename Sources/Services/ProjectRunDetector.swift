import Foundation

/// One way of running the open file or its project in the terminal.
public struct RunPlan: Identifiable, Equatable {
    public let id: String
    public let title: String
    /// Shell script run with the project folder (`directory`) as the working directory.
    public let command: String
    public let directory: URL
    /// Port of the web server the command starts, when it is one.
    public let port: Int?

    public init(id: String, title: String, command: String, directory: URL, port: Int? = nil) {
        self.id = id
        self.title = title
        self.command = command
        self.directory = directory
        self.port = port
    }
}

/// Works out how to run what is open: single scripts and real projects (Node, Python, Go, Rust, Java, C/C++, PHP,
/// Ruby, .NET…). The first plan is what the Run button does; the rest are offered on a long press.
public enum ProjectRunDetector {

    public static func plans(activeFile: URL?, projectRoot: URL, fileManager fm: FileManager = .default) -> [RunPlan] {
        let root = projectRoot.standardizedFileURL
        let file = activeFile?.standardizedFileURL
        let folders = searchFolders(from: file, root: root)
        var project: [RunPlan] = []
        var found = Set<String>()
        for folder in folders {
            for plan in projectPlans(in: folder, activeFile: file, fm: fm) where !found.contains(plan.id) {
                found.insert(plan.id)
                project.append(plan)
            }
            // The nearest folder with a manifest wins; outer manifests only add nothing new.
            if !project.isEmpty { break }
        }
        let single = file.map { filePlans($0, projectFolder: folders.first { hasManifest($0, fm: fm) } ?? $0.deletingLastPathComponent(), fm: fm) } ?? []
        let ordered = preferFile(file, fm: fm, hasProject: !project.isEmpty) ? single + project : project + single
        var unique = Set<String>()
        return ordered.filter { unique.insert($0.command + $0.directory.path).inserted }
    }

    // MARK: - Where to look

    static func searchFolders(from file: URL?, root: URL) -> [URL] {
        var folders: [URL] = []
        if let file, file.path.hasPrefix(root.path + "/") {
            var folder = file.deletingLastPathComponent()
            while folder.path.hasPrefix(root.path), folders.count < 12 {
                folders.append(folder)
                if folder.path == root.path { break }
                folder = folder.deletingLastPathComponent()
            }
        } else if let file {
            folders.append(file.deletingLastPathComponent())
        }
        if !folders.contains(where: { $0.path == root.path }) { folders.append(root) }
        return folders
    }

    private static let manifests = ["package.json", "requirements.txt", "pyproject.toml", "manage.py", "go.mod", "Cargo.toml",
                                    "pom.xml", "build.gradle", "build.gradle.kts", "CMakeLists.txt", "Makefile",
                                    "composer.json", "artisan", "Gemfile", "mix.exs"]

    private static func hasManifest(_ folder: URL, fm: FileManager) -> Bool {
        manifests.contains { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
            || !files(in: folder, withExtension: "csproj", fm: fm).isEmpty
    }

    // MARK: - Choosing between the file and the project

    /// Whether Run should execute the open file itself before the project command.
    static func preferFile(_ file: URL?, fm: FileManager, hasProject: Bool) -> Bool {
        guard let file else { return false }
        if !hasProject { return true }
        let ext = file.pathExtension.lowercased()
        let head = read(file, limit: 4096)
        if head.hasPrefix("#!") { return true }
        if isTestFile(file) { return true }
        let parts = file.deletingLastPathComponent().pathComponents.suffix(3).map { $0.lowercased() }
        let insideSources = parts.contains { ["src", "app", "pages", "components", "routes", "lib", "internal", "cmd", "pkg", "controllers", "models", "views", "public"].contains($0) }
        switch ext {
        case "py":
            // A script with its own entry point runs by itself; modules of an app run through the project.
            let text = read(file, limit: 200_000)
            return text.contains("__name__") && text.contains("__main__") && !insideSources && file.lastPathComponent != "manage.py"
        case "js", "mjs", "cjs", "ts":
            return !insideSources && !isPackageEntry(file, fm: fm)
        case "sh", "bash", "rb", "pl", "lua", "php":
            return !insideSources
        default:
            return false
        }
    }

    private static func isPackageEntry(_ file: URL, fm: FileManager) -> Bool {
        var folder = file.deletingLastPathComponent()
        for _ in 0..<6 {
            if let package = json(folder.appendingPathComponent("package.json")) {
                let main = (package["main"] as? String) ?? "index.js"
                let name = file.deletingPathExtension().lastPathComponent.lowercased()
                return folder.appendingPathComponent(main).standardizedFileURL.path == file.path
                    || ["index", "main", "server", "app"].contains(name)
            }
            folder = folder.deletingLastPathComponent()
        }
        return false
    }

    static func isTestFile(_ file: URL) -> Bool {
        let name = file.lastPathComponent.lowercased()
        return name.contains(".test.") || name.contains(".spec.") || name.hasPrefix("test_") && name.hasSuffix(".py")
            || name.hasSuffix("_test.py") || name.hasSuffix("_test.go")
    }

    // MARK: - Projects

    private static func projectPlans(in folder: URL, activeFile: URL?, fm: FileManager) -> [RunPlan] {
        func has(_ name: String) -> Bool { fm.fileExists(atPath: folder.appendingPathComponent(name).path) }
        var plans: [RunPlan] = []
        if has("package.json") { plans += nodePlans(folder, fm: fm) }
        if has("manage.py") {
            plans.append(RunPlan(id: "django", title: "Django: runserver", command: python(folder, fm: fm) + " && \(interpreter(folder, fm: fm)) manage.py runserver 0.0.0.0:8000",
                                 directory: folder, port: 8000))
        } else if has("requirements.txt") || has("pyproject.toml") {
            plans += pythonProjectPlans(folder, fm: fm)
        }
        if has("go.mod") {
            var target = "."
            if let activeFile, activeFile.pathExtension == "go", activeFile.deletingLastPathComponent().path != folder.path,
               read(activeFile, limit: 4096).contains("package main") {
                target = "./" + relative(activeFile.deletingLastPathComponent(), to: folder)
            }
            plans.append(RunPlan(id: "go", title: "go run \(target)", command: need("go", "go") + " && go run \(quote(target))", directory: folder))
            plans.append(RunPlan(id: "go-test", title: "go test ./...", command: need("go", "go") + " && go test ./...", directory: folder))
        }
        if has("Cargo.toml") {
            let setup = need("cargo", "rust cargo build-base")
            plans.append(RunPlan(id: "cargo", title: "cargo run", command: setup + " && cargo run", directory: folder))
            plans.append(RunPlan(id: "cargo-test", title: "cargo test", command: setup + " && cargo test", directory: folder))
        }
        if has("pom.xml") {
            let text = read(folder.appendingPathComponent("pom.xml"), limit: 200_000)
            let setup = need("mvn", "openjdk17-jdk maven")
            if text.contains("spring-boot") {
                plans.append(RunPlan(id: "spring", title: "mvn spring-boot:run", command: setup + " && mvn -q spring-boot:run", directory: folder, port: 8080))
            } else if let mainClass = javaMainClass(folder.appendingPathComponent("src/main/java"), fm: fm) {
                plans.append(RunPlan(id: "maven", title: "mvn exec:java", command: setup + " && mvn -q compile exec:java -Dexec.mainClass=\(quote(mainClass))", directory: folder))
            }
            plans.append(RunPlan(id: "maven-package", title: "mvn package", command: setup + " && mvn -q package", directory: folder))
        }
        if has("build.gradle") || has("build.gradle.kts") {
            let text = read(folder.appendingPathComponent(has("build.gradle") ? "build.gradle" : "build.gradle.kts"), limit: 200_000)
            let task = text.contains("spring") ? "bootRun" : "run"
            let gradle = has("gradlew") ? "sh ./gradlew" : "gradle"
            let setup = has("gradlew") ? need("javac", "openjdk17-jdk") : need("gradle", "openjdk17-jdk gradle")
            plans.append(RunPlan(id: "gradle", title: "gradle \(task)", command: setup + " && \(gradle) \(task)", directory: folder,
                                 port: task == "bootRun" ? 8080 : nil))
        }
        if has("CMakeLists.txt") {
            let text = read(folder.appendingPathComponent("CMakeLists.txt"), limit: 200_000)
            let target = firstMatch(#"add_executable\s*\(\s*([A-Za-z0-9_\-\$\{\}]+)"#, in: text) ?? ""
            let run = target.isEmpty || target.contains("$") ? "find build -maxdepth 2 -type f -perm -u+x ! -path '*CMakeFiles*' | head -n 1 | sh -c 'read f; \"./$f\"'" : "./build/\(target)"
            plans.append(RunPlan(id: "cmake", title: "cmake build && run", command: need("cmake", "cmake build-base") + " && cmake -S . -B build && cmake --build build -j2 && " + run, directory: folder))
        }
        if has("Makefile") {
            let text = read(folder.appendingPathComponent("Makefile"), limit: 100_000)
            let hasRun = text.components(separatedBy: "\n").contains { $0.hasPrefix("run:") }
            if !text.contains("theos") {
                plans.append(RunPlan(id: "make", title: hasRun ? "make run" : "make", command: need("make", "build-base") + (hasRun ? " && make run" : " && make"), directory: folder))
            }
        }
        if has("artisan") {
            plans.append(RunPlan(id: "laravel", title: "php artisan serve", command: needPHP + " && php artisan serve --host=0.0.0.0 --port=8000", directory: folder, port: 8000))
        } else if has("composer.json") {
            let docroot = has("public/index.php") ? "public" : "."
            plans.append(RunPlan(id: "php-server", title: "PHP built-in server", command: needPHP + " && php -S 0.0.0.0:8000 -t \(docroot)", directory: folder, port: 8000))
        }
        if has("bin/rails") {
            plans.append(RunPlan(id: "rails", title: "rails server", command: ruby + " && bin/rails server", directory: folder, port: 3000))
        } else if has("Gemfile"), let activeFile, activeFile.pathExtension == "rb" {
            plans.append(RunPlan(id: "bundle", title: "bundle exec ruby", command: ruby + " && bundle exec ruby \(quote(relative(activeFile, to: folder)))", directory: folder))
        }
        if has("mix.exs") {
            plans.append(RunPlan(id: "mix", title: "mix run", command: need("mix", "elixir") + " && mix deps.get && mix run --no-halt", directory: folder))
        }
        if !files(in: folder, withExtension: "csproj", fm: fm).isEmpty {
            plans.append(RunPlan(id: "dotnet", title: "dotnet run", command: need("dotnet", "dotnet8-sdk") + " && dotnet run", directory: folder))
        }
        return plans
    }

    static func nodePlans(_ folder: URL, fm: FileManager) -> [RunPlan] {
        guard let package = json(folder.appendingPathComponent("package.json")) else { return [] }
        let scripts = (package["scripts"] as? [String: Any])?.compactMapValues { $0 as? String } ?? [:]
        let deps = Array(((package["dependencies"] as? [String: Any]) ?? [:]).keys) + Array(((package["devDependencies"] as? [String: Any]) ?? [:]).keys)
        let manager: String
        if fm.fileExists(atPath: folder.appendingPathComponent("pnpm-lock.yaml").path) { manager = "pnpm" }
        else if fm.fileExists(atPath: folder.appendingPathComponent("yarn.lock").path) { manager = "yarn" }
        else { manager = "npm" }
        var setup = need("npm", "nodejs npm")
        if manager == "pnpm" { setup += " && (command -v pnpm >/dev/null 2>&1 || npm install -g pnpm)" }
        if manager == "yarn" { setup += " && (command -v yarn >/dev/null 2>&1 || npm install -g yarn)" }
        if !deps.isEmpty { setup += " && ([ -d node_modules ] || \(manager) install)" }
        let ports: [(String, Int)] = [("next", 3000), ("vite", 5173), ("react-scripts", 3000), ("nuxt", 3000), ("@angular/cli", 4200),
                                      ("astro", 4321), ("@sveltejs/kit", 5173), ("expo", 8081), ("express", 3000)]
        let port = ports.first { name, _ in deps.contains(name) }?.1
        var plans: [RunPlan] = []
        let order = ["dev", "start", "serve", "build", "test"]
        let names = order.filter { scripts[$0] != nil } + scripts.keys.filter { !order.contains($0) }.sorted()
        for name in names.prefix(8) {
            let serves = ["dev", "start", "serve", "preview"].contains(name)
            plans.append(RunPlan(id: "npm:\(name)", title: "\(manager) run \(name)", command: setup + " && \(manager) run \(quote(name))",
                                 directory: folder, port: serves ? port : nil))
        }
        if plans.isEmpty {
            let main = (package["main"] as? String) ?? "index.js"
            if fm.fileExists(atPath: folder.appendingPathComponent(main).path) {
                plans.append(RunPlan(id: "node-main", title: "node \(main)", command: setup + " && node \(quote(main))", directory: folder))
            }
        }
        plans.append(RunPlan(id: "npm-install", title: "\(manager) install", command: need("npm", "nodejs npm") + " && \(manager) install", directory: folder))
        return plans
    }

    private static func pythonProjectPlans(_ folder: URL, fm: FileManager) -> [RunPlan] {
        let setup = python(folder, fm: fm)
        let requirements = (read(folder.appendingPathComponent("requirements.txt"), limit: 100_000)
            + read(folder.appendingPathComponent("pyproject.toml"), limit: 100_000)).lowercased()
        for name in ["main.py", "app.py", "run.py", "server.py", "bot.py", "src/main.py"] {
            let url = folder.appendingPathComponent(name)
            guard fm.fileExists(atPath: url.path) else { continue }
            let text = read(url, limit: 200_000)
            let module = String(name.dropLast(3)).replacingOccurrences(of: "/", with: ".")
            if requirements.contains("fastapi") && text.contains("FastAPI(") {
                let app = firstMatch(#"(\w+)\s*=\s*FastAPI\("#, in: text) ?? "app"
                return [RunPlan(id: "uvicorn", title: "uvicorn \(module):\(app)", command: setup + " && (command -v uvicorn >/dev/null || pip install uvicorn) && uvicorn \(module):\(app) --host 0.0.0.0 --port 8000 --reload", directory: folder, port: 8000)]
            }
            let streamlit = text.contains("import streamlit")
            if streamlit {
                return [RunPlan(id: "streamlit", title: "streamlit run \(name)", command: setup + " && streamlit run \(quote(name))", directory: folder, port: 8501)]
            }
            return [RunPlan(id: "python-main", title: "python \(name)", command: setup + " && \(interpreter(folder, fm: fm)) \(quote(name))", directory: folder,
                            port: text.contains("Flask(") ? 5000 : nil)]
        }
        if requirements.contains("pytest") {
            return [RunPlan(id: "pytest-all", title: "pytest", command: setup + " && (command -v pytest >/dev/null || pip install pytest) && pytest -q", directory: folder)]
        }
        return []
    }

    /// The interpreter a plan runs with: `python` inside the venv, `python3` when there is none.
    static func interpreter(_ folder: URL, fm: FileManager) -> String {
        usesVenv(folder, fm: fm) ? "python" : "python3"
    }

    private static func usesVenv(_ folder: URL, fm: FileManager) -> Bool {
        fm.fileExists(atPath: folder.appendingPathComponent("requirements.txt").path)
            || read(folder.appendingPathComponent("pyproject.toml"), limit: 100_000).contains("[project]")
    }

    /// Creates / activates `.venv` and installs the requirements when they changed.
    static func python(_ folder: URL, fm: FileManager) -> String {
        let hasRequirements = fm.fileExists(atPath: folder.appendingPathComponent("requirements.txt").path)
        var steps = need("python3", "python3 py3-pip py3-virtualenv")
        guard usesVenv(folder, fm: fm) else { return steps }
        steps += " && ([ -d .venv ] || python3 -m venv .venv) && . .venv/bin/activate"
        if hasRequirements {
            steps += " && ([ .venv/.3012-deps -nt requirements.txt ] || (pip install -r requirements.txt && touch .venv/.3012-deps))"
        } else {
            steps += " && ([ .venv/.3012-deps -nt pyproject.toml ] || (pip install -e . && touch .venv/.3012-deps))"
        }
        return steps
    }

    // MARK: - Single files

    private static func filePlans(_ file: URL, projectFolder: URL, fm: FileManager) -> [RunPlan] {
        let folder = file.deletingLastPathComponent()
        let name = file.lastPathComponent
        let stem = file.deletingPathExtension().lastPathComponent
        let ext = file.pathExtension.lowercased()
        let head = read(file, limit: 8192)
        let q = quote(name)
        func plan(_ id: String, _ title: String, _ command: String, directory: URL? = nil, port: Int? = nil) -> RunPlan {
            RunPlan(id: id, title: title, command: command, directory: directory ?? folder, port: port)
        }
        var plans: [RunPlan] = []
        switch ext {
        case "py":
            let venvFolder = fm.fileExists(atPath: projectFolder.appendingPathComponent("requirements.txt").path) ? projectFolder : folder
            let setup = python(venvFolder, fm: fm)
            let path = quote(relative(file, to: venvFolder))
            if isTestFile(file) {
                plans.append(plan("file-test", "pytest \(name)", setup + " && (command -v pytest >/dev/null || pip install pytest) && pytest -q \(path)", directory: venvFolder))
            }
            if head.contains("import streamlit") {
                plans.append(plan("file-streamlit", "streamlit run \(name)", setup + " && streamlit run \(path)", directory: venvFolder, port: 8501))
            }
            plans.append(plan("file", "python \(name)", setup + " && \(interpreter(venvFolder, fm: fm)) \(path)", directory: venvFolder))
        case "js", "mjs", "cjs", "jsx":
            let setup = need("node", "nodejs npm") + dependencies(projectFolder, from: folder, fm: fm)
            if isTestFile(file) {
                plans.append(plan("file-test", "node --test \(name)", setup + " && node --test \(q)"))
            }
            plans.append(plan("file", "node \(name)", setup + " && node \(q)"))
        case "ts", "tsx", "mts", "cts":
            let setup = need("node", "nodejs npm") + dependencies(projectFolder, from: folder, fm: fm)
            plans.append(plan("file", "tsx \(name)", setup + " && npx -y tsx \(q)"))
        case "go":
            let setup = need("go", "go")
            plans.append(isTestFile(file) ? plan("file-test", "go test", setup + " && go test -v ./")
                                          : plan("file", "go run \(name)", setup + " && go run \(q)"))
        case "rs":
            plans.append(plan("file", "rustc \(name)", need("rustc", "rust build-base") + " && rustc \(q) -o /tmp/a3012.out && /tmp/a3012.out"))
        case "c":
            plans.append(plan("file", "gcc \(name)", need("gcc", "build-base") + " && gcc -Wall -O1 \(q) -o /tmp/a3012.out -lm -lpthread && /tmp/a3012.out"))
        case "cpp", "cc", "cxx":
            plans.append(plan("file", "g++ \(name)", need("g++", "build-base") + " && g++ -std=c++20 -Wall -O1 \(q) -o /tmp/a3012.out -lpthread && /tmp/a3012.out"))
        case "java":
            plans.append(plan("file", "java \(name)", need("javac", "openjdk17-jdk") + " && java \(q)"))
        case "sh", "bash", "zsh":
            let shell = head.hasPrefix("#!") && head.prefix(40).contains("bash") || ext == "bash" ? "bash" : (ext == "zsh" ? "zsh" : "sh")
            let setup = shell == "sh" ? "true" : need(shell, shell)
            plans.append(plan("file", "\(shell) \(name)", setup + " && \(shell) \(q)"))
        case "rb":
            plans.append(plan("file", "ruby \(name)", ruby + " && ruby \(q)"))
        case "php":
            if name == "index.php" {
                plans.append(plan("file-server", "PHP server", needPHP + " && php -S 0.0.0.0:8000", port: 8000))
            }
            plans.append(plan("file", "php \(name)", needPHP + " && php \(q)"))
        case "lua":
            plans.append(plan("file", "lua \(name)", need("lua5.4", "lua5.4") + " && lua5.4 \(q)"))
        case "pl":
            plans.append(plan("file", "perl \(name)", need("perl", "perl") + " && perl \(q)"))
        case "exs":
            plans.append(plan("file", "elixir \(name)", need("elixir", "elixir") + " && elixir \(q)"))
        case "nim":
            plans.append(plan("file", "nim r \(name)", need("nim", "nim") + " && nim r \(q)"))
        case "ml":
            plans.append(plan("file", "ocaml \(name)", need("ocaml", "ocaml") + " && ocaml \(q)"))
        case "zig":
            plans.append(plan("file", "zig run \(name)", need("zig", "zig") + " && zig run \(q)"))
        case "sql":
            plans.append(plan("file", "sqlite3 < \(name)", need("sqlite3", "sqlite") + " && sqlite3 \(quote(stem + ".db")) < \(q)"))
        default:
            // A shebang makes any text file runnable, e.g. a script without an extension.
            if head.hasPrefix("#!") {
                let interpreter = head.components(separatedBy: "\n").first.map { String($0.dropFirst(2)).trimmingCharacters(in: .whitespaces) } ?? "/bin/sh"
                let words = interpreter.split(separator: " ").map(String.init)
                let program = words.first?.hasSuffix("/env") == true ? words.dropFirst().joined(separator: " ") : words.first ?? "sh"
                plans.append(plan("file", "\(program) \(name)", "\(program) \(q)"))
            }
        }
        return plans
    }

    // MARK: - Helpers

    /// Installs a missing tool (apk is available on every terminal VM; Debian / Ubuntu translate it to apt).
    static func need(_ probe: String, _ packages: String) -> String {
        "(command -v \(probe) >/dev/null 2>&1 || apk --wait 600 add --no-cache \(packages))"
    }

    private static let needPHP = "(command -v php >/dev/null 2>&1 || (apk --wait 600 add --no-cache php83 && { [ -e /usr/bin/php ] || ln -s /usr/bin/php83 /usr/bin/php; }))"
    private static let ruby = "(command -v ruby >/dev/null 2>&1 || apk --wait 600 add --no-cache ruby ruby-bundler ruby-dev build-base)"

    /// Installs the project's packages when missing. Paths are relative: the command runs inside the VM.
    private static func dependencies(_ project: URL, from folder: URL, fm: FileManager) -> String {
        guard let package = json(project.appendingPathComponent("package.json")),
              !((package["dependencies"] as? [String: Any]) ?? [:]).isEmpty,
              !fm.fileExists(atPath: project.appendingPathComponent("node_modules").path) else { return "" }
        let depth = folder.standardizedFileURL.pathComponents.count - project.standardizedFileURL.pathComponents.count
        guard depth > 0 else { return " && npm install" }
        return " && (cd \(Array(repeating: "..", count: depth).joined(separator: "/")) && npm install)"
    }

    static func quote(_ raw: String) -> String {
        if !raw.isEmpty && raw.allSatisfy({ $0.isLetter || $0.isNumber || "._-/:".contains($0) }) { return raw }
        return "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func relative(_ url: URL, to folder: URL) -> String {
        let path = url.standardizedFileURL.path
        let base = folder.standardizedFileURL.path
        return path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : path
    }

    private static func read(_ url: URL, limit: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        return String(decoding: handle.readData(ofLength: limit), as: UTF8.self)
    }

    private static func json(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func files(in folder: URL, withExtension ext: String, fm: FileManager) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { ($0 as NSString).pathExtension == ext }
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)),
              match.numberOfRanges > 1 else { return nil }
        return (text as NSString).substring(with: match.range(at: 1))
    }

    private static func javaMainClass(_ source: URL, fm: FileManager) -> String? {
        guard let walker = fm.enumerator(atPath: source.path) else { return nil }
        var checked = 0
        while let path = walker.nextObject() as? String, checked < 500 {
            guard path.hasSuffix(".java") else { continue }
            checked += 1
            if read(source.appendingPathComponent(path), limit: 100_000).contains("static void main") {
                return String(path.dropLast(5)).replacingOccurrences(of: "/", with: ".")
            }
        }
        return nil
    }
}
