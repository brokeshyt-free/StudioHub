import Foundation

public enum StyleCategory: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case stickmanMinimal = "stickman_minimal"
    case animeComic = "anime_comic"
    case threeDTechnical = "three_d_technical"
    case cinemaRealism = "cinema_realism"
    case fineArtPrint = "fine_art_print"
    case stylizedRetro = "stylized_retro"
    case custom = "custom"

    public var displayName: String {
        switch self {
        case .stickmanMinimal: return "Stickman & Minimal"
        case .animeComic: return "Anime & Comic"
        case .threeDTechnical: return "3D & Technical"
        case .cinemaRealism: return "Cinema & Realism"
        case .fineArtPrint: return "Fine Art & Print"
        case .stylizedRetro: return "Stylized & Retro"
        case .custom: return "Custom"
        }
    }
}

public enum StylePass: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case depth
    case lineart

    public var badgeLabel: String {
        switch self {
        case .depth: return "DEPTH"
        case .lineart: return "LINE"
        }
    }
}

/// FLUX/ControlNet/video-aware art style pack (`style.v1.json`).
public struct StylePack: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var schemaVersion: String
    public var id: String
    public var name: String
    public var category: StyleCategory
    public var tagline: String
    public var writingTone: String
    public var directorRules: String
    public var surfaceTemplate: String
    public var negativePrompt: String
    public var preferredPass: StylePass
    public var depthWeight: Double
    public var lineartWeight: Double
    public var denoise: Double
    public var motionSuffix: String
    public var defaultFPS: Int
    public var textureLoRA: String?
    public var textureLoRAScale: Double
    public var isCustom: Bool

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case id
        case name
        case category
        case tagline
        case writingTone = "writing_tone"
        case directorRules = "director_rules"
        case surfaceTemplate = "surface_template"
        case negativePrompt = "negative_prompt"
        case preferredPass = "preferred_pass"
        case depthWeight = "depth_weight"
        case lineartWeight = "lineart_weight"
        case denoise
        case motionSuffix = "motion_suffix"
        case defaultFPS = "default_fps"
        case textureLoRA = "texture_lora"
        case textureLoRAScale = "texture_lora_scale"
    }

    public init(
        schemaVersion: String = "style.v1",
        id: String,
        name: String,
        category: StyleCategory,
        tagline: String = "",
        writingTone: String = "",
        directorRules: String = "",
        surfaceTemplate: String,
        negativePrompt: String = "",
        preferredPass: StylePass = .depth,
        depthWeight: Double = 0.85,
        lineartWeight: Double = 0.55,
        denoise: Double = 0.80,
        motionSuffix: String = "",
        defaultFPS: Int = 24,
        textureLoRA: String? = nil,
        textureLoRAScale: Double = 0.8,
        isCustom: Bool = false
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.category = category
        self.tagline = tagline
        self.writingTone = writingTone
        self.directorRules = directorRules
        self.surfaceTemplate = surfaceTemplate
        self.negativePrompt = negativePrompt
        self.preferredPass = preferredPass
        self.depthWeight = depthWeight
        self.lineartWeight = lineartWeight
        self.denoise = denoise
        self.motionSuffix = motionSuffix
        self.defaultFPS = defaultFPS
        self.textureLoRA = textureLoRA
        self.textureLoRAScale = textureLoRAScale
        self.isCustom = isCustom
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(String.self, forKey: .schemaVersion) ?? "style.v1"
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.category = try c.decodeIfPresent(StyleCategory.self, forKey: .category) ?? .custom
        self.tagline = try c.decodeIfPresent(String.self, forKey: .tagline) ?? ""
        self.writingTone = try c.decodeIfPresent(String.self, forKey: .writingTone) ?? ""
        self.directorRules = try c.decodeIfPresent(String.self, forKey: .directorRules) ?? ""
        self.surfaceTemplate = try c.decode(String.self, forKey: .surfaceTemplate)
        self.negativePrompt = try c.decodeIfPresent(String.self, forKey: .negativePrompt) ?? ""
        self.preferredPass = try c.decodeIfPresent(StylePass.self, forKey: .preferredPass) ?? .depth
        self.depthWeight = try c.decodeIfPresent(Double.self, forKey: .depthWeight) ?? 0.85
        self.lineartWeight = try c.decodeIfPresent(Double.self, forKey: .lineartWeight) ?? 0.55
        self.denoise = try c.decodeIfPresent(Double.self, forKey: .denoise) ?? 0.80
        self.motionSuffix = try c.decodeIfPresent(String.self, forKey: .motionSuffix) ?? ""
        self.defaultFPS = try c.decodeIfPresent(Int.self, forKey: .defaultFPS) ?? 24
        self.textureLoRA = try c.decodeIfPresent(String.self, forKey: .textureLoRA)
        self.textureLoRAScale = try c.decodeIfPresent(Double.self, forKey: .textureLoRAScale) ?? 0.8
        self.isCustom = false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schemaVersion, forKey: .schemaVersion)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(category, forKey: .category)
        try c.encode(tagline, forKey: .tagline)
        try c.encode(writingTone, forKey: .writingTone)
        try c.encode(directorRules, forKey: .directorRules)
        try c.encode(surfaceTemplate, forKey: .surfaceTemplate)
        try c.encode(negativePrompt, forKey: .negativePrompt)
        try c.encode(preferredPass, forKey: .preferredPass)
        try c.encode(depthWeight, forKey: .depthWeight)
        try c.encode(lineartWeight, forKey: .lineartWeight)
        try c.encode(denoise, forKey: .denoise)
        try c.encode(motionSuffix, forKey: .motionSuffix)
        try c.encode(defaultFPS, forKey: .defaultFPS)
        try c.encodeIfPresent(textureLoRA, forKey: .textureLoRA)
        try c.encode(textureLoRAScale, forKey: .textureLoRAScale)
    }

    /// Merges the shot's `surface_prompt` into `surfaceTemplate` (`{prompt}` placeholder or suffix).
    public func applyToSurfacePrompt(_ base: String) -> String {
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTpl = surfaceTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTpl.isEmpty else { return trimmedBase }
        let styleOnly = trimmedTpl.replacingOccurrences(of: "{prompt}", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,."))
        if trimmedBase.isEmpty {
            return styleOnly
        }
        if !styleOnly.isEmpty && trimmedBase.lowercased().contains(styleOnly.prefix(40).lowercased()) {
            return trimmedBase
        }
        if trimmedTpl.contains("{prompt}") {
            return trimmedTpl.replacingOccurrences(of: "{prompt}", with: trimmedBase)
        }
        return "\(trimmedBase), \(trimmedTpl)"
    }

    public func applyToMotionPrompt(_ base: String) -> String {
        let b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = motionSuffix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return b }
        guard !b.isEmpty else { return s }
        if b.lowercased().contains(s.lowercased()) { return b }
        return "\(b), \(s)"
    }

    public func applyNegativePrompt(_ base: String) -> String {
        let b = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let n = negativePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return b }
        guard !b.isEmpty else { return n }
        if b.lowercased().contains(n.lowercased()) { return b }
        return "\(b), \(n)"
    }

    /// Returns a copy of `shot` with this style's prompts applied.
    /// Preserves custom per-shot ControlNet weights when the shot already explicitly targets this style.
    public func applying(to shot: Shot, overrideWeights: Bool? = nil) -> Shot {
        var copy = shot
        let alreadyPinned = (shot.controlnet.stylePreset?.lowercased() == id.lowercased())
        let shouldOverride = overrideWeights ?? !alreadyPinned
        copy.controlnet.stylePreset = id
        copy.controlnet.surfacePrompt = applyToSurfacePrompt(shot.controlnet.surfacePrompt)
        copy.controlnet.negativePrompt = applyNegativePrompt(shot.controlnet.negativePrompt)
        if shouldOverride {
            copy.controlnet.weights.depth = depthWeight
            copy.controlnet.weights.lineart = lineartWeight
            copy.controlnet.weights.denoise = denoise
        }
        copy.motionPrompt = applyToMotionPrompt(shot.motionPrompt)
        return copy
    }
}

/// Community `sdxl_prompt_styler` / Fooocus JSON entry format for drop-in compatibility.
private struct CommunityPromptStyle: Decodable {
    let name: String
    let prompt: String
    let negativePrompt: String?

    enum CodingKeys: String, CodingKey {
        case name
        case prompt
        case negativePrompt = "negative_prompt"
    }
}

public enum StudioStyleCatalog {
    /// 30 deduplicated, FLUX-tuned built-in art styles (6 categories × 5 distinct styles).
    public static let builtIn: [StylePack] = [
        // 1. Stickman & Minimal (5)
        StylePack(
            id: "stickman_whiteboard",
            name: "Stickman Whiteboard",
            category: .stickmanMinimal,
            tagline: "Black dry-erase marker on white",
            writingTone: "Crisp, witty, direct step-by-step explainer.",
            directorRules: "Use very simple clean Sculta silhouettes and flat open space so ControlNet draws crisp 2D stick-figure marker art.",
            surfaceTemplate: "{prompt}, minimal stickman whiteboard explainer illustration, crisp black dry-erase marker outlines on bright clean white background, simplified 2D doodle shapes, tiny blue and red marker accent lines, completely flat 2D, no shading",
            negativePrompt: "photorealistic, 3d render, heavy shading, gradient background, grime, clutter, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.25, lineartWeight: 1.15, denoise: 0.85,
            motionSuffix: "clean 2D whiteboard animation motion, crisp steady marker lines, no flicker"
        ),
        StylePack(
            id: "stickman_colored",
            name: "Stickman Colored",
            category: .stickmanMinimal,
            tagline: "Vibrant flat-color 2D stickman explainer",
            writingTone: "Punchy, playful, energetic, clear cause-and-effect.",
            directorRules: "Use simple clean Sculta silhouettes and uncluttered framing so ControlNet renders vibrant 2D stickman cartoon art.",
            surfaceTemplate: "{prompt}, vibrant 2D colored stickman explainer illustration, crisp uniform smooth black ink outlines, bright cheerful flat solid colors, minimal simple cel-shaded accents, clean 2D animation frame",
            negativePrompt: "photorealistic, 3d render, grainy photo, muddy shadows, complex grime, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.30, lineartWeight: 1.15, denoise: 0.84,
            motionSuffix: "snappy clean 2D cartoon animation motion, crisp steady black outlines, no flicker"
        ),
        StylePack(
            id: "stickman_neon",
            name: "Stickman Neon",
            category: .stickmanMinimal,
            tagline: "Glowing cyan & orange on pure black",
            writingTone: "Fast-paced, dramatic, punchy action narration.",
            directorRules: "Use bold high-separation silhouettes over sparse empty space for glowing neon line clarity.",
            surfaceTemplate: "{prompt}, sleek dark neon stickman action animation frame, pure deep black background, glowing cyan and electric orange vector outlines, dynamic neon rim glow, crisp minimal 2D animation effects",
            negativePrompt: "photorealistic, daylight, white background, noisy texture, muddy gray, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.30, lineartWeight: 1.15, denoise: 0.84,
            motionSuffix: "energetic fluid 2D neon motion streaks, clean glowing lines on pure black, no flicker"
        ),
        StylePack(
            id: "flat_vector",
            name: "Flat Vector",
            category: .stickmanMinimal,
            tagline: "Geometric science explainer, no outlines",
            writingTone: "Clear, authoritative, curious science storytelling.",
            directorRules: "Use clean geometric blocking, strong foreground-background separation, and crisp simple forms.",
            surfaceTemplate: "{prompt}, crisp modern flat vector science explainer illustration, clean geometric shapes, zero black outlines, bold harmonious palette of deep navy, coral orange, teal, and warm gold, subtle smooth gradients, soft rounded edges",
            negativePrompt: "photorealistic, black ink outlines, rough sketch, noisy grain, muddy colors, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.45, lineartWeight: 1.00, denoise: 0.82,
            motionSuffix: "smooth polished 2D motion-graphics animation, clean vector stability, no jitter"
        ),
        StylePack(
            id: "chalkboard_sketch",
            name: "Chalkboard Sketch",
            category: .stickmanMinimal,
            tagline: "Powdery white chalk on dark green board",
            writingTone: "Thoughtful, clear, lecture-style clarity.",
            directorRules: "Keep geometry legible with crisp silhouettes and room for chalk hatching.",
            surfaceTemplate: "{prompt}, hand-drawn classroom chalkboard illustration on matte dusty dark slate-green blackboard, crisp powdery white chalk outlines with soft smudged chalk dust shading, subtle pale yellow and blue chalk highlights",
            negativePrompt: "photorealistic, glossy 3d, white paper, neon glow, digital blur, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.35, lineartWeight: 1.15, denoise: 0.84,
            motionSuffix: "subtle gentle chalk-boil stop-motion animation feel, steady clean lines",
            defaultFPS: 16
        ),

        // 2. Anime, Comic & Illustration (5)
        StylePack(
            id: "cel_shaded_anime",
            name: "Cel-Shaded Anime",
            category: .animeComic,
            tagline: "Theatrical 2D Japanese anime",
            writingTone: "Vivid, dramatic, emotionally resonant, crisp pacing.",
            directorRules: "Compose strong cinematic silhouettes with clear depth layers for painted sky and foreground linework.",
            surfaceTemplate: "{prompt}, theatrical Japanese cel-shaded anime keyframe, crisp fine dark ink outlines, clean layered two-tone cel shading, luminous painted clouds and rich vibrant foliage, atmospheric perspective",
            negativePrompt: "photorealistic, 3d cgi, muddy brushwork, western cartoon, blurry outlines, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.55, lineartWeight: 1.05, denoise: 0.82,
            motionSuffix: "fluid high-budget 2D anime animation motion, crisp stable lineart, no flicker"
        ),
        StylePack(
            id: "bw_manga",
            name: "B&W Manga",
            category: .animeComic,
            tagline: "G-pen ink & halftone screentones",
            writingTone: "Taut, sharp, dramatic, punchy short sentences.",
            directorRules: "Use bold high-contrast framing with crisp overlapping silhouettes for dramatic ink depth.",
            surfaceTemplate: "{prompt}, crisp black-and-white Japanese manga illustration, fine G-pen black ink outlines, sharp halftone screentone shading, dramatic speed lines and solid ink blacks on crisp white manga paper",
            negativePrompt: "color, photorealistic, 3d render, soft blurry gradient, watercolor, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.40, lineartWeight: 1.20, denoise: 0.82,
            motionSuffix: "punchy dynamic monochrome manga motion, crisp ink line stability, no flicker"
        ),
        StylePack(
            id: "chibi_cute_2d",
            name: "Chibi Cute 2D",
            category: .animeComic,
            tagline: "Chunky rounded pastel cartoon",
            writingTone: "Friendly, upbeat, lighthearted, easy to follow.",
            directorRules: "Keep proportions slightly chunky and compact with simple cheerful framing.",
            surfaceTemplate: "{prompt}, cute rounded chibi 2D cartoon illustration, chunky smooth dark outlines, bright cheerful pastel color palette, adorable simplified stubby proportions, clean soft flat shading",
            negativePrompt: "photorealistic, gritty, dark horror, sharp scary edges, realistic grime, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.40, lineartWeight: 1.05, denoise: 0.84,
            motionSuffix: "bouncy playful 2D cartoon animation, smooth crisp outlines, no flicker"
        ),
        StylePack(
            id: "graphic_novel_ink",
            name: "Graphic Novel",
            category: .animeComic,
            tagline: "Bold Western brush-ink & cross-hatch",
            writingTone: "Bold, punchy, dramatic documentary storytelling.",
            directorRules: "Favor bold strong geometry and dramatic shadow-casting angles.",
            surfaceTemplate: "{prompt}, bold Western graphic novel comic book illustration, thick crisp black brush-ink outlines, sharp angular cross-hatching, deep solid black spot shadows, punchy muted halftone palette of burnt orange, slate blue, and warm cream",
            negativePrompt: "photorealistic, soft pastel, glossy 3d, airbrushed, blurry, watermark, speech bubbles, text",
            preferredPass: .lineart,
            depthWeight: 0.50, lineartWeight: 1.15, denoise: 0.82,
            motionSuffix: "bold crisp comic-book motion, steady heavy ink outlines, no shimmer"
        ),
        StylePack(
            id: "ink_watercolor",
            name: "Ink & Watercolor",
            category: .animeComic,
            tagline: "Fountain pen & translucent wash on paper",
            writingTone: "Warm, reflective, observant, evocative phrasing.",
            directorRules: "Keep open breathing room for airy watercolor washes and delicate edge outlines.",
            surfaceTemplate: "{prompt}, hand-drawn fountain pen ink and watercolor wash illustration on textured cold-press cotton paper, expressive delicate black ink linework, translucent layered ochre, slate-blue, and pine watercolor washes, soft pigment granulation",
            negativePrompt: "photorealistic, neon, glossy plastic, heavy 3d render, harsh digital edges, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.45, lineartWeight: 1.00, denoise: 0.84,
            motionSuffix: "gentle graceful painterly watercolor motion, soft organic flow, no jitter"
        ),

        // 3. 3D & Technical (5)
        StylePack(
            id: "clean_3d_explainer",
            name: "Clean 3D Explainer",
            category: .threeDTechnical,
            tagline: "Matte minimalist technical 3D",
            writingTone: "Clear, precise, objective engineering narration.",
            directorRules: "Use crisp exact proportions, clean separation between moving parts, and uncluttered studio staging.",
            surfaceTemplate: "{prompt}, clean 3D technical explainer render, matte soft-touch plastics and brushed aluminum, crisp global illumination, muted neutral light-gray environment with subtle orange and steel accents, soft ambient occlusion shadows",
            negativePrompt: "grimy, noisy grain, cluttered background, cartoon outlines, muddy dark shadows, watermark, text",
            preferredPass: .depth,
            depthWeight: 0.95, lineartWeight: 0.65, denoise: 0.75,
            motionSuffix: "smooth precise mechanical 3D animation, steady studio lighting, zero flicker"
        ),
        StylePack(
            id: "blueprint_cad",
            name: "Blueprint CAD",
            category: .threeDTechnical,
            tagline: "White drafting lines on Prussian blue",
            writingTone: "Exact, factual, technical-manual precision.",
            directorRules: "Keep sharp mechanical contours and distinct structural layers so orthographic drafting lines stay legible.",
            surfaceTemplate: "{prompt}, technical cyanotype architectural blueprint CAD illustration, crisp fine white drafting lines and clean hatching on deep Prussian blue paper, subtle faint coordinate grid, exact mechanical contours, flat matte ink",
            negativePrompt: "photorealistic, 3d glossy, bokeh, lens blur, grime, messy sketch, watermark, letters, text",
            preferredPass: .lineart,
            depthWeight: 0.45, lineartWeight: 1.15, denoise: 0.80,
            motionSuffix: "steady controlled mechanical schematic motion, crisp white lines on deep blue, no flicker"
        ),
        StylePack(
            id: "isometric_clay_diorama",
            name: "Clay Diorama",
            category: .threeDTechnical,
            tagline: "Tactile handmade polymer clay miniature",
            writingTone: "Warm, clear, tactile, charming storytelling.",
            directorRules: "Stage scenes like compact miniature cutaway dioramas with crisp chunky geometry.",
            surfaceTemplate: "{prompt}, tactile handmade polymer clay diorama miniature, soft matte sculpted plasticine with subtle organic texture, rounded edges, warm cozy studio lighting, handcrafted stop-motion miniature aesthetic",
            negativePrompt: "photorealistic full-scale, sharp metallic wireframe, flat 2d, neon cyberpunk, watermark, text",
            preferredPass: .depth,
            depthWeight: 1.00, lineartWeight: 0.40, denoise: 0.82,
            motionSuffix: "subtle tactile claymation stop-motion movement, cozy steady miniature lighting",
            defaultFPS: 16
        ),
        StylePack(
            id: "stylized_3d_feature",
            name: "Stylized 3D",
            category: .threeDTechnical,
            tagline: "Polished animated-feature CGI",
            writingTone: "Engaging, cinematic, accessible, vivid imagery.",
            directorRules: "Use readable beveled silhouettes and strong three-point depth staging.",
            surfaceTemplate: "{prompt}, stylized modern animated feature film 3D CGI render, appealing beveled proportions, soft painterly textures with subtle subsurface scattering, vibrant crisp daylight, polished studio lighting",
            negativePrompt: "flat 2d, gritty noisy grain, dark horror, rough wireframe, muddy shadows, watermark, text",
            preferredPass: .depth,
            depthWeight: 0.88, lineartWeight: 0.50, denoise: 0.82,
            motionSuffix: "smooth polished animated-film 3D motion, consistent vibrant lighting, no flicker"
        ),
        StylePack(
            id: "low_poly_3d",
            name: "Low-Poly 3D",
            category: .threeDTechnical,
            tagline: "Crisp flat-shaded geometric triangles",
            writingTone: "Crisp, modern, punchy, structured narration.",
            directorRules: "Keep forms clean, angular, and boldly separated for faceted flat shading.",
            surfaceTemplate: "{prompt}, crisp faceted low-poly 3D game art, sharp flat-shaded geometric triangles, clean bright daylight, harmonious stylized matte colors, crisp shadow edges",
            negativePrompt: "photorealistic, smooth high-poly skin, noisy grain, blurry textures, ink outlines, watermark, text",
            preferredPass: .depth,
            depthWeight: 0.90, lineartWeight: 0.65, denoise: 0.80,
            motionSuffix: "clean steady low-poly 3D motion, sharp geometric facets, no shimmer"
        ),

        // 4. Cinema & Realism (5)
        StylePack(
            id: "gritty_documentary_35mm",
            name: "Gritty 35mm",
            category: .cinemaRealism,
            tagline: "Muted overcast documentary film",
            writingTone: "Short, concrete sentences. Physical facts first. Zero cliches.",
            directorRules: "Use grounded real-world proportions, natural overcast documentary lighting, and realistic camera heights.",
            surfaceTemplate: "{prompt}, gritty 35mm documentary film still, overcast diffused daylight, natural muted earthy tones, authentic subtle film grain, weathered realistic surfaces and dust",
            negativePrompt: "cartoon, anime, 3d cgi plastic, oversaturated neon, glossy artificial render, watermark, text",
            preferredPass: .depth,
            depthWeight: 0.90, lineartWeight: 0.50, denoise: 0.80,
            motionSuffix: "natural grounded documentary camera movement, realistic physics and dust, subtle film grain"
        ),
        StylePack(
            id: "industrial_studio_macro",
            name: "Industrial Macro",
            category: .cinemaRealism,
            tagline: "Dark slate studio product lighting",
            writingTone: "Sharp, crisp, engineering-showcase narration.",
            directorRules: "Isolate the hero subject cleanly with uncluttered surrounding space for dark studio rim lighting.",
            surfaceTemplate: "{prompt}, industrial studio photography aesthetic, clean softbox rim lighting, razor-sharp brushed metal and matte rubber micro-textures, neutral dark slate studio backdrop, crisp specular highlights",
            negativePrompt: "cartoon, cluttered outdoor mess, noisy grain, muddy shadows, flat 2d, watermark, text",
            preferredPass: .depth,
            depthWeight: 0.95, lineartWeight: 0.60, denoise: 0.78,
            motionSuffix: "silky smooth controlled studio product motion, steady crisp rim reflections"
        ),
        StylePack(
            id: "golden_hour_cinema",
            name: "Golden-Hour Cinema",
            category: .cinemaRealism,
            tagline: "Warm backlit amber sun & long shadows",
            writingTone: "Sweeping, evocative, grounded, cinematic pacing.",
            directorRules: "Place key light low for dramatic warm rim light and long directional shadows across the scene.",
            surfaceTemplate: "{prompt}, golden-hour cinema film still, low warm amber sunlight cutting through backlit atmospheric haze and dust, long cool slate shadows, rich theatrical dynamic range, sharp realistic textures",
            negativePrompt: "cartoon, anime, flat fluorescent light, muddy gray, oversaturated plastic, watermark, text",
            preferredPass: .depth,
            depthWeight: 0.85, lineartWeight: 0.45, denoise: 0.82,
            motionSuffix: "smooth sweeping cinematic motion, natural glowing dust particles, steady golden light"
        ),
        StylePack(
            id: "cinematic_noir",
            name: "Dark Noir B&W",
            category: .cinemaRealism,
            tagline: "High-contrast B&W chiaroscuro",
            writingTone: "Spare, moody, suspenseful, crisp short lines.",
            directorRules: "Use strong directional lighting and bold silhouette contrast for dramatic black-and-white chiaroscuro.",
            surfaceTemplate: "{prompt}, high-contrast dark noir black-and-white cinema still, deep crushed ink blacks, dramatic chiaroscuro rim lighting, glistening wet highlights, subtle silver halide film grain, moody suspenseful atmosphere",
            negativePrompt: "color, bright pastel, cartoon, flat daylight, cheerful, watermark, text",
            preferredPass: .depth,
            depthWeight: 0.90, lineartWeight: 0.55, denoise: 0.80,
            motionSuffix: "slow tense atmospheric noir motion, steady deep shadows, subtle mist drift"
        ),
        StylePack(
            id: "scifi_cyberpunk",
            name: "Sci-Fi Cyberpunk",
            category: .cinemaRealism,
            tagline: "Rainy neon magenta & cyan night",
            writingTone: "Sleek, sharp, atmospheric futuristic storytelling.",
            directorRules: "Stage crisp reflective surfaces and layered silhouettes to catch vibrant night neon glow.",
            surfaceTemplate: "{prompt}, rainy photorealistic sci-fi neon cyberpunk night scene, vivid electric magenta, cyan, and amber neon reflections on wet surfaces, atmospheric mist, deep moody night shadows, sharp cinematic detail",
            negativePrompt: "bright sunny daylight, flat cartoon, pastel, dry dusty sepia, watermark, text",
            preferredPass: .depth,
            depthWeight: 0.88, lineartWeight: 0.50, denoise: 0.82,
            motionSuffix: "smooth atmospheric night motion, subtle falling rain and steady neon reflections"
        ),

        // 5. Fine Art & Print (5)
        StylePack(
            id: "paper_cutout",
            name: "Paper Cutout",
            category: .fineArtPrint,
            tagline: "Layered matte cardstock shadow-box",
            writingTone: "Crisp, clear, editorial essay storytelling.",
            directorRules: "Stack geometry in clear distinct foreground, midground, and background depth planes.",
            surfaceTemplate: "{prompt}, multi-layered handcrafted paper cutout diorama illustration, crisp matte colored cardstock silhouettes stacked with realistic depth and soft directional drop shadows, subtle fibrous paper grain, warm terracotta, teal, sage, and cream palette",
            negativePrompt: "photorealistic metal, glossy plastic, messy blur, dark neon, watermark, text",
            preferredPass: .depth,
            depthWeight: 0.95, lineartWeight: 0.60, denoise: 0.82,
            motionSuffix: "gentle layered parallax papercraft motion, crisp matte paper edges, steady soft shadows"
        ),
        StylePack(
            id: "charcoal_sketch",
            name: "Charcoal Sketch",
            category: .fineArtPrint,
            tagline: "Smudged monochrome on cream paper",
            writingTone: "Measured, dramatic, reflective, documentary tone.",
            directorRules: "Emphasize bold silhouette contours and clear tonal massing for charcoal contrast.",
            surfaceTemplate: "{prompt}, expressive fine-art compressed charcoal and graphite sketch on textured warm off-white toothy drawing paper, bold dark smudged shadows, crisp directional hatch strokes, soft chalky white highlights, monochrome",
            negativePrompt: "color, glossy 3d, neon, flat vector, photorealistic, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.40, lineartWeight: 1.10, denoise: 0.84,
            motionSuffix: "subtle organic hand-drawn charcoal motion, gentle paper texture stability, no heavy flicker",
            defaultFPS: 16
        ),
        StylePack(
            id: "ukiyo_e_woodblock",
            name: "Ukiyo-e Woodblock",
            category: .fineArtPrint,
            tagline: "Indigo & vermilion Japanese print",
            writingTone: "Poetic yet concise, rhythmic, vivid imagery.",
            directorRules: "Compose strong graphic layered planes and stylized sweeping contours.",
            surfaceTemplate: "{prompt}, traditional Japanese Ukiyo-e woodblock print on textured washi paper, rich indigo, vermilion, ochre, and warm cream mineral pigments, bold crisp black keyblock outlines, flat layered tones, stylized flowing dust and clouds",
            negativePrompt: "photorealistic, 3d cgi, neon cyberpunk, glossy plastic, blurry gradient, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.45, lineartWeight: 1.10, denoise: 0.84,
            motionSuffix: "graceful stylized woodblock print motion, steady crisp ink outlines, minimal flicker"
        ),
        StylePack(
            id: "risograph_print",
            name: "Risograph Print",
            category: .fineArtPrint,
            tagline: "Fluorescent pink & cobalt halftone",
            writingTone: "Modern, punchy, indie-editorial voice.",
            directorRules: "Use bold high-contrast shapes with clean separation between graphic zones.",
            surfaceTemplate: "{prompt}, two-color risograph indie print illustration on warm uncoated cream paper, vibrant fluorescent pink and deep cobalt blue soy-ink halftone dot grain, subtle vintage overprint layering, bold graphic contrast",
            negativePrompt: "photorealistic full color, glossy 3d, muddy brown, soft airbrush, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.45, lineartWeight: 1.05, denoise: 0.84,
            motionSuffix: "crisp energetic indie print motion, steady halftone texture, minimal flicker"
        ),
        StylePack(
            id: "stained_glass",
            name: "Stained Glass",
            category: .fineArtPrint,
            tagline: "Jewel-toned mosaic & black lead lines",
            writingTone: "Grand, mythic, crisp, resonant storytelling.",
            directorRules: "Keep bold iconic silhouettes and clear geometric partitions for luminous glass panels.",
            surfaceTemplate: "{prompt}, luminous cathedral stained-glass mosaic illustration, bold thick black lead cames dividing glowing jewel-toned ruby, sapphire, emerald, and amber textured glass segments, radiant backlit glow",
            negativePrompt: "photorealistic matte, flat gray, fuzzy sketch, washed out pastel, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.40, lineartWeight: 1.15, denoise: 0.84,
            motionSuffix: "slow radiant backlit shimmer across stained glass, steady bold black lead lines"
        ),

        // 6. Stylized, Dark & Retro (5)
        StylePack(
            id: "frosted_glass_3d",
            name: "Frosted Glass 3D",
            category: .stylizedRetro,
            tagline: "Translucent icy-white 3D refraction",
            writingTone: "Sleek, minimal, calm, futuristic narration.",
            directorRules: "Use clean sculpted forms with crisp edges so frosted refraction and rim highlights pop.",
            surfaceTemplate: "{prompt}, translucent frosted glassmorphism 3D sculpture render on clean cool pale-gray background, delicate icy refraction, soft diffused studio rim lighting, sleek matte translucent glass surfaces",
            negativePrompt: "muddy brown, gritty dirt, cartoon outlines, harsh neon, busy background, watermark, text",
            preferredPass: .depth,
            depthWeight: 0.95, lineartWeight: 0.55, denoise: 0.80,
            motionSuffix: "smooth serene glassy 3D motion, delicate steady ice refraction"
        ),
        StylePack(
            id: "found_footage_horror",
            name: "Found-Footage",
            category: .stylizedRetro,
            tagline: "Grainy night-vision green camcorder",
            writingTone: "Tense, clipped, eerie, realistic field-report tone.",
            directorRules: "Keep grounded eye-level or slightly off-axis framing with strong fog/depth separation.",
            surfaceTemplate: "{prompt}, eerie night-vision found-footage camera frame in grainy monochrome emerald-green, harsh blown-out headlight glare, heavy dark edge vignette, atmospheric night fog, raw archival camcorder realism",
            negativePrompt: "bright daylight, colorful cartoon, glossy 3d, clean studio, watermark, text, timestamp",
            preferredPass: .depth,
            depthWeight: 0.90, lineartWeight: 0.45, denoise: 0.82,
            motionSuffix: "subtle tense handheld night-vision camera movement, realistic fog drift, subtle grain"
        ),
        StylePack(
            id: "dark_gothic_ink",
            name: "Dark Gothic Ink",
            category: .stylizedRetro,
            tagline: "Ice-blue rim-lit ink on pure black",
            writingTone: "Intense, sharp, mythic, atmospheric minimalism.",
            directorRules: "Emphasize dramatic isolated silhouettes and deep negative space for razor-sharp rim lighting.",
            surfaceTemplate: "{prompt}, dramatic dark gothic ink illustration on pure pitch-black background, razor-sharp glowing ice-blue and pale-white rim lighting tracing the silhouettes, crisp fine ink hatching, deep crushed black shadows",
            negativePrompt: "bright daylight, warm pastel, cheerful cartoon, muddy gray background, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.50, lineartWeight: 1.15, denoise: 0.82,
            motionSuffix: "dramatic slow sweeping shadow motion, crisp glowing ice-blue rim lines on pure black"
        ),
        StylePack(
            id: "synthwave_retro",
            name: "Synthwave Retro",
            category: .stylizedRetro,
            tagline: "Neon purple sunset & cyan laser grid",
            writingTone: "High-energy, stylish, bold 80s retro-future tone.",
            directorRules: "Use clean geometric horizon lines and bold reflective shapes for glowing retro grid perspective.",
            surfaceTemplate: "{prompt}, vibrant 1980s synthwave retrowave illustration, glowing neon purple and magenta striped sunset sky, glowing cyan laser perspective grid, sleek metallic chrome reflections, crisp neon mist",
            negativePrompt: "overcast daylight, sepia, flat beige, dull gray, rough pencil sketch, watermark, text",
            preferredPass: .depth,
            depthWeight: 0.85, lineartWeight: 0.65, denoise: 0.82,
            motionSuffix: "smooth gliding retro-future motion, steady glowing cyan grid and neon atmosphere"
        ),
        StylePack(
            id: "pixel_art_16bit",
            name: "Pixel Art (16-Bit)",
            category: .stylizedRetro,
            tagline: "Crisp classic 16-bit retro game art",
            writingTone: "Playful, crisp, punchy, gaming-inspired narration.",
            directorRules: "Keep silhouettes bold, simple, and instantly readable at low pixel density.",
            surfaceTemplate: "{prompt}, crisp vibrant 16-bit retro video game pixel art, sharp distinct square pixels, clean selective dithering shading, rich cohesive classic 16-bit color palette, crisp pixel-art outlines",
            negativePrompt: "photorealistic, blurry anti-aliasing, smooth gradient, 3d cgi render, watermark, text",
            preferredPass: .lineart,
            depthWeight: 0.40, lineartWeight: 1.10, denoise: 0.84,
            motionSuffix: "crisp snappy retro pixel-art animation, stable square pixels, no muddy blur",
            defaultFPS: 16
        ),
    ]

    /// Loads all built-in styles merged with any custom `.json` packs inside `customDirectory`.
    /// Supports both `style.v1.json` (single object or array) and standard community
    /// `sdxl_prompt_styler` / Fooocus `[{ "name", "prompt", "negative_prompt" }]` arrays.
    public static func loadAll(customDirectory: URL = StudioPaths().stylesDirectory) -> [StylePack] {
        var byID: [String: Int] = [:]
        var result: [StylePack] = []
        for s in builtIn {
            byID[s.id] = result.count
            result.append(s)
        }

        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: customDirectory, includingPropertiesForKeys: nil) else {
            return result
        }
        let decoder = AtomicIO.makeDecoder()

        for file in entries.filter({ $0.pathExtension.lowercased() == "json" }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let data = try? Data(contentsOf: file) else { continue }
            var loaded: [StylePack] = []

            if var single = try? decoder.decode(StylePack.self, from: data) {
                single.isCustom = true
                loaded.append(single)
            } else if let arr = try? decoder.decode([StylePack].self, from: data) {
                loaded.append(contentsOf: arr.map {
                    var copy = $0
                    copy.isCustom = true
                    return copy
                })
            } else if let community = try? decoder.decode([CommunityPromptStyle].self, from: data) {
                for item in community {
                    let trimmedName = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let trimmedPrompt = item.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedName.isEmpty, !trimmedPrompt.isEmpty else { continue }
                    let slug = slugify(trimmedName)
                    let lower = trimmedPrompt.lowercased()
                    let isLine = ["anime", "manga", "sketch", "comic", "ink", "lineart", "blueprint", "stickman", "vector", "pixel", "chalk", "woodblock", "ukiyo"].contains { lower.contains($0) }
                    loaded.append(StylePack(
                        id: slug,
                        name: trimmedName,
                        category: .custom,
                        tagline: "Imported from \(file.lastPathComponent)",
                        surfaceTemplate: trimmedPrompt,
                        negativePrompt: item.negativePrompt ?? "",
                        preferredPass: isLine ? .lineart : .depth,
                        depthWeight: isLine ? 0.45 : 0.88,
                        lineartWeight: isLine ? 1.10 : 0.50,
                        denoise: 0.82,
                        isCustom: true
                    ))
                }
            }

            for pack in loaded {
                if let existingIdx = byID[pack.id] {
                    result[existingIdx] = pack
                } else {
                    byID[pack.id] = result.count
                    result.append(pack)
                }
            }
        }
        return result
    }

    public static func resolve(id: String?, customDirectory: URL = StudioPaths().stylesDirectory) -> StylePack? {
        guard let raw = id?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        let all = loadAll(customDirectory: customDirectory)
        return all.first(where: { $0.id.lowercased() == lower || $0.name.lowercased() == lower })
    }

    public static func slugify(_ raw: String) -> String {
        let mapped = raw.lowercased().map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? $0 : "_" }
        let collapsed = String(mapped).replacingOccurrences(of: "_+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
        return collapsed.isEmpty ? "custom_style" : collapsed
    }
}
