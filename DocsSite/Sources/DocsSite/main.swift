import Kiln

let repositoryURL = "https://github.com/john-eevee/Viinovi"

let site = KilnSite(
  name: "viinovi",
  // GitHub Pages project site: https://john-eevee.github.io/Viinovi/
  url: "https://viinovi.github.io",
  basePath: "/viinovi",
  author: "viinovi contributors",
  description:
    "A local workbench for tracing and comparing computational experiments.",
  image: "viinovi.png",
  repository: .init(
    name: "GitHub",
    url: repositoryURL,
    editURI: "\(repositoryURL)/edit/main/Docs/"
  ),
  copyright: "© 2026 The Viinovi Authors. Licensed under FUNR v1.0.",
  theme: .custom(
    directory: "Theme",
    palette: .autoLightDark(
      primary: Color("#061152"),
      accent: Color("#fe6655")
    ),
    logo: "viinovi.svg",
    favicons: [FavIcon(type: .svg, path: "viinovi.svg")]
  ),
  social: [.init(icon: .github, link: repositoryURL)],
  extraCSS: ["logo.css"],
  navigation: {
    Page("Welcome", "index.md")
    Section("Guides") {
      Page("Architecture", "architecture.md")
      Page("Workflows", "workflows.md")
      Page("Workflow releases", "workflow-releases.md")
      Page("Artifact Catalog", "artifact-catalog.md")
    }
    Link("Source", repositoryURL)
  }
)

print("Building site into ./site ...")
try await Kiln.build(
  site,
  contentDirectory: "../Docs",
  outputDirectory: "site",
  linkChecking: .warn
)
print("Done. Serve it with: python3 -m http.server --directory site")
