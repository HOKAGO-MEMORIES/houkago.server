package com.houkago.server.content.post.metadata;

import java.nio.charset.StandardCharsets;
import java.text.Normalizer;
import java.time.LocalDate;
import java.time.format.DateTimeFormatter;
import java.time.format.DateTimeParseException;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.regex.Pattern;

import org.springframework.stereotype.Component;

import tools.jackson.databind.json.JsonMapper;

import com.houkago.server.content.post.policy.PostSourceStatus;
import com.houkago.server.content.post.policy.PostSyncStatus;
import com.houkago.server.content.post.policy.PostVisibility;

@Component
public class PostMetadataMapper {

	private static final Pattern SLUG = Pattern.compile("[\\p{L}\\p{N}\\p{M}._-]+");
	private static final int MAX_TEXT_BYTES = 65_535;
	private static final Set<String> ALLOWED_CATEGORIES = Set.of("algorithm", "development", "cs", "project", "blog");
	private static final Set<String> ALLOWED_STATUSES = Set.of("draft", "published", "archived");
	private static final DateTimeFormatter DATE_FORMATTER = DateTimeFormatter.ISO_LOCAL_DATE;

	public PostMetadataMapping map(PostMetadataInput input) {
		if (input == null) {
			throw new InvalidPostMetadataException("metadata input is required");
		}

		String title = bounded("title", requireText("title", input.title()), 255);
		String slug = normalizeSlug(input.slug());
		LocalDate date = parseRequiredDate("date", input.date());
		String description = requireText("description", input.description());
		requireTextCapacity("description", description.getBytes(StandardCharsets.UTF_8).length);
		String category = requireAllowedCategory(input.category());
		String status = requireAllowedStatus(input.status());

		return new PostMetadataMapping(
				title,
				slug,
				date,
				description,
				category,
				mapSourceStatus(status),
				PostSyncStatus.ACTIVE,
				mapVisibility(status),
				normalizeTags(input.tags()),
				parseOptionalDate("updated", input.updated()),
				bounded("thumbnail", input.thumbnail(), 512),
				bounded("series", input.series(), 255),
				Boolean.TRUE.equals(input.featured()),
				bounded("platform", input.platform(), 64),
				bounded("problemId", input.problemId(), 128));
	}

	private static String normalizeSlug(String value) {
		requireText("slug", value);
		String slug = Normalizer.normalize(value, Normalizer.Form.NFC);
		if (!SLUG.matcher(slug).matches() || slug.equals(".") || slug.equals("..")
				|| ALLOWED_CATEGORIES.contains(slug.toLowerCase(Locale.ROOT))) {
			throw new InvalidPostMetadataException("slug must be a valid, non-reserved blog route segment");
		}
		return bounded("slug", slug, 200);
	}

	private static String bounded(String field, String value, int limit) {
		if (value != null && value.codePointCount(0, value.length()) > limit) {
			throw new InvalidPostMetadataException(field + " must not exceed " + limit + " characters");
		}
		return value;
	}

	private static void requireTextCapacity(String field, int bytes) {
		if (bytes > MAX_TEXT_BYTES) {
			throw new InvalidPostMetadataException(field + " must not exceed " + MAX_TEXT_BYTES + " UTF-8 bytes");
		}
	}

	private static String requireText(String field, String value) {
		if (value == null) {
			throw new InvalidPostMetadataException(field + " is required");
		}

		String trimmed = value.trim();
		if (trimmed.isEmpty()) {
			throw new InvalidPostMetadataException(field + " must not be blank");
		}
		return trimmed;
	}

	private static String requireAllowedCategory(String value) {
		String category = requireText("category", value).toLowerCase(Locale.ROOT);
		if (!ALLOWED_CATEGORIES.contains(category)) {
			throw new InvalidPostMetadataException("category has unsupported value: " + value);
		}
		return switch (category) {
			case "project", "blog" -> "development";
			default -> category;
		};
	}

	private static String requireAllowedStatus(String value) {
		String status = requireText("status", value).toLowerCase(Locale.ROOT);
		if (!ALLOWED_STATUSES.contains(status)) {
			throw new InvalidPostMetadataException("status has unsupported value: " + value);
		}
		return status;
	}

	private static LocalDate parseRequiredDate(String field, String value) {
		return parseDate(field, requireText(field, value));
	}

	private static LocalDate parseOptionalDate(String field, String value) {
		if (value == null || value.isBlank()) {
			return null;
		}
		return parseDate(field, value.trim());
	}

	private static LocalDate parseDate(String field, String value) {
		try {
			LocalDate date = LocalDate.parse(value, DATE_FORMATTER);
			if (date.getYear() < 1000 || date.getYear() > 9999) {
				throw new InvalidPostMetadataException(field + " must be between 1000-01-01 and 9999-12-31");
			}
			return date;
		} catch (DateTimeParseException exception) {
			throw new InvalidPostMetadataException(field + " must use YYYY-MM-DD format: " + value);
		}
	}

	private static List<String> normalizeTags(List<String> tags) {
		if (tags == null) {
			return List.of();
		}
		if (tags.stream().anyMatch(tag -> tag == null || tag.isBlank())) {
			throw new InvalidPostMetadataException("tags must not contain null or blank entries");
		}
		// Check compact JSON, including escaping and delimiters, before the first database write.
		String json = JsonMapper.shared().writeValueAsString(tags);
		requireTextCapacity("tags", json.getBytes(StandardCharsets.UTF_8).length);
		return List.copyOf(tags);
	}

	private static PostSourceStatus mapSourceStatus(String status) {
		return switch (status) {
			case "draft" -> PostSourceStatus.DRAFT;
			case "published" -> PostSourceStatus.PUBLISHED;
			case "archived" -> PostSourceStatus.ARCHIVED;
			default -> throw new InvalidPostMetadataException("status has unsupported value: " + status);
		};
	}

	private static PostVisibility mapVisibility(String status) {
		return "published".equals(status) ? PostVisibility.PUBLIC : PostVisibility.PRIVATE;
	}
}
