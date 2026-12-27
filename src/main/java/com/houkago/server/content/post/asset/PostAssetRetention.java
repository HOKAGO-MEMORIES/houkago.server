package com.houkago.server.content.post.asset;

import static java.nio.file.LinkOption.NOFOLLOW_LINKS;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.nio.file.attribute.FileTime;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.UUID;
import java.util.regex.Pattern;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/** Runs under the same worker lock as activation. Unknown layouts are never collected. */
final class PostAssetRetention {

	private static final Logger log = LoggerFactory.getLogger(PostAssetRetention.class);
	private static final Pattern COMMIT = Pattern.compile("[0-9a-f]{40}(?:[0-9a-f]{24})?");
	private static final Path RELEASES = Path.of("releases");

	private PostAssetRetention() {
	}

	static Path currentTarget(Path root) {
		try {
			Path link = root.resolve("current");
			if (Files.isSymbolicLink(link)) {
				Path target = Files.readSymbolicLink(link);
				if (RELEASES.equals(target.getParent()) && isCommit(target)) {
					return target;
				}
			}
		} catch (IOException exception) {
			log.warn("event=post_asset_retention status=SKIPPED errorType={}", exception.getClass().getSimpleName());
		}
		return null;
	}

	static void afterActivation(Path root, String generation, Path previous, int retain) {
		Path active = RELEASES.resolve(generation);
		// On a retry there is no reliable way to reconstruct the rollback target from mtime.
		if (retain < 2 || previous == null || previous.equals(active) || !active.equals(currentTarget(root))
				|| !Files.isDirectory(root.resolve(RELEASES), NOFOLLOW_LINKS)
				|| !isSnapshot(root.resolve(previous)) || !isSnapshot(root.resolve(active))) {
			return;
		}
		try {
			List<Release> candidates = new ArrayList<>();
			try (var releases = Files.newDirectoryStream(root.resolve(RELEASES))) {
				for (Path path : releases) {
					if (isCommit(path) && !path.equals(root.resolve(active)) && !path.equals(root.resolve(previous))
							&& isSnapshot(path) && hasOnlyPosts(path)) {
						candidates.add(new Release(path, Files.getLastModifiedTime(path, NOFOLLOW_LINKS)));
					}
				}
			}
			candidates.sort(Comparator.comparing(Release::modified).reversed().thenComparing(Release::path));
			Instant cutoff = Instant.now().minus(7, ChronoUnit.DAYS);
			int removed = 0;
			for (int index = retain - 2; index < candidates.size(); index++) {
				Release candidate = candidates.get(index);
				if (!candidate.modified().toInstant().isBefore(cutoff) || !safeTree(candidate.path())) {
					continue;
				}
				if (!active.equals(currentTarget(root))) {
					return;
				}
				// A failed removal must never leave a partially reusable release at a commit path.
				Path retired = candidate.path().resolveSibling(".retiring-" + UUID.randomUUID());
				Files.move(candidate.path(), retired, StandardCopyOption.ATOMIC_MOVE);
				PostPublicAssetSnapshotPublisher.deleteTree(retired);
				removed++;
			}
			log.info("event=post_asset_retention status=SUCCESS removed={}", removed);
		} catch (IOException | RuntimeException exception) {
			// Activation has committed. A cleanup error must not cause a second switch.
			log.warn("event=post_asset_retention status=FAILED errorType={}", exception.getClass().getSimpleName());
		}
	}

	private static boolean isCommit(Path path) {
		return COMMIT.matcher(path.getFileName().toString()).matches();
	}

	private static boolean isSnapshot(Path path) {
		return Files.isDirectory(path, NOFOLLOW_LINKS) && Files.isDirectory(path.resolve("posts"), NOFOLLOW_LINKS);
	}

	private static boolean hasOnlyPosts(Path path) throws IOException {
		try (var children = Files.list(path)) {
			return children.allMatch(child -> child.getFileName().toString().equals("posts"));
		}
	}

	private static boolean safeTree(Path path) throws IOException {
		try (var tree = Files.walk(path)) {
			return tree.allMatch(item -> Files.isDirectory(item, NOFOLLOW_LINKS)
					|| Files.isRegularFile(item, NOFOLLOW_LINKS));
		}
	}

	private record Release(Path path, FileTime modified) {
	}
}
