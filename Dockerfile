FROM registry.access.redhat.com/ubi9/ubi AS jdtls-download
WORKDIR /jdtls
RUN curl -fsSL -o jdtls.tar.gz https://download.eclipse.org/jdtls/milestones/1.63.0/jdt-language-server-1.63.0-202610191322.tar.gz &&\
	tar -xvf jdtls.tar.gz --no-same-owner &&\
	chmod 755 /jdtls/bin/jdtls &&\
        rm -rf jdtls.tar.gz &&\
        # Replace bundled jars with fixed versions (CVE-2026-75140 jsoup,
        # CVE-2026-119078 commons-codec). The upstream jdt.ls distribution
        # still ships the vulnerable versions, and both replacements are
        # OSGi bundles with the same Bundle-SymbolicName, so swapping the
        # jar and updating the config.ini references is sufficient.
        curl -fsSL -o /jdtls/plugins/org.jsoup_1.24.1.jar https://repo1.maven.org/maven2/org/jsoup/jsoup/1.24.1/jsoup-1.24.1.jar &&\
        rm -f /jdtls/plugins/org.jsoup_1.23.2.jar &&\
        curl -fsSL -o /jdtls/plugins/org.apache.commons.commons-codec_1.23.0.jar https://repo1.maven.org/maven2/commons-codec/commons-codec/1.23.0/commons-codec-1.23.0.jar &&\
        rm -f /jdtls/plugins/org.apache.commons.commons-codec_1.22.1.jar &&\
        sed -i 's/org\.jsoup_1\.23\.2\.jar/org.jsoup_1.24.1.jar/g; s/org\.apache\.commons\.commons-codec_1\.22\.1\.jar/org.apache.commons.commons-codec_1.23.0.jar/g' /jdtls/config*/config.ini

COPY jdtls-bin-override/jdtls.py /jdtls/bin/jdtls.py

FROM registry.access.redhat.com/ubi9/ubi AS fernflower
RUN dnf install -y maven-openjdk17 git-core --setopt=install_weak_deps=False && dnf clean all && rm -rf /var/cache/dnf
# Fetch only the decompiler sources. GitHub rate limits the full source archive (HTTP 429).
RUN git clone --quiet --depth 1 --filter=blob:none --sparse --branch idea/231.9011.34 \
        https://github.com/JetBrains/intellij-community.git /intellij-community-idea-231.9011.34 && \
    git -C /intellij-community-idea-231.9011.34 sparse-checkout set plugins/java-decompiler/engine
WORKDIR /intellij-community-idea-231.9011.34/plugins/java-decompiler/engine
RUN ./gradlew build -x test && rm -rf /root/.gradle
RUN mkdir /output && cp ./build/libs/fernflower.jar /output

FROM registry.access.redhat.com/ubi9/ubi AS addon-build
RUN dnf install -y java-21-openjdk-devel wget zip --nodocs --setopt=install_weak_deps=0 && dnf clean all && rm -rf /var/cache/dnf
RUN curl -fsSL -o /tmp/apache-maven.tar.gz https://archive.apache.org/dist/maven/maven-3/3.9.15/binaries/apache-maven-3.9.15-bin.tar.gz && \
    tar -xzf /tmp/apache-maven.tar.gz -C /usr/local/ && \
    rm /tmp/apache-maven.tar.gz
WORKDIR /app
COPY ./ /app/
ENV JAVA_HOME /usr/lib/jvm/java-21-openjdk
RUN /usr/local/apache-maven-3.9.15/bin/mvn clean install -DskipTests=true
# Download maven index data
WORKDIR /maven-index-data
RUN set -e; \
  URL=$(wget -qO- https://api.github.com/repos/konveyor/maven-search-index/releases/latest \
    | grep '"browser_download_url".*maven-index-data.*\.zip' \
    | sed -E 's/.*"browser_download_url": "([^"]+)".*/\1/' \
    || true); \
  if [ -z "$URL" ]; then \
    echo "Falling back to direct download"; \
    URL=https://github.com/konveyor/maven-search-index/releases/download/v2025-11-11/maven-index-data-v20251112021242.zip; \
  fi; \
  wget -q "$URL" -O maven-index-data.zip && \
  unzip maven-index-data.zip && \
  rm maven-index-data.zip

FROM registry.access.redhat.com/ubi9/ubi-minimal
# Java 1.8 is required for backwards compatibility with older versions of Gradle
# JDT.LS 1.63.0 (built on Eclipse 2026-09) requires a Java 25 runtime
RUN microdnf install -y python39 java-1.8.0-openjdk-devel java-25-openjdk-devel tar gzip zip --nodocs --setopt=install_weak_deps=0 && microdnf clean all && rm -rf /var/cache/dnf
ENV JAVA_HOME /usr/lib/jvm/java-25-openjdk
# Specify Java 1.8 home for usage with gradle wrappers
ENV JAVA8_HOME /usr/lib/jvm/java-1.8.0-openjdk
ENV M2_HOME /usr/local/apache-maven-3.9.15

# Copy "download sources" gradle task. This is needed to download project sources.
RUN mkdir /root/.gradle
COPY ./gradle/build.gradle /usr/local/etc/task.gradle
COPY ./gradle/build-v9.gradle /usr/local/etc/task-v9.gradle
# Copy the maven index text file used to filter out open source libraries
COPY hack/maven.default.index /usr/local/etc/maven.default.index

COPY --from=jdtls-download /jdtls /jdtls/
COPY --from=addon-build /usr/local/apache-maven-3.9.15/ /usr/local/apache-maven-3.9.15/
RUN ln -s /usr/local/apache-maven-3.9.15/bin/mvn /usr/bin/mvn
COPY --from=addon-build /root/.m2/repository/io/konveyor/tackle/java-analyzer-bundle.core/1.0.0-SNAPSHOT/java-analyzer-bundle.core-1.0.0-SNAPSHOT.jar /jdtls/plugins/
COPY --from=addon-build /root/.m2/repository/io/konveyor/tackle/java-analyzer-bundle.core/1.0.0-SNAPSHOT/java-analyzer-bundle.core-1.0.0-SNAPSHOT.jar /jdtls/java-analyzer-bundle/java-analyzer-bundle.core/target/java-analyzer-bundle.core-1.0.0-SNAPSHOT.jar
COPY --from=fernflower /output/fernflower.jar /bin/fernflower.jar
COPY --from=addon-build /maven-index-data/central.archive-metadata.txt /usr/local/etc/maven-index.txt

RUN ln -sf /root/.m2 /.m2 && chgrp -R 0 /root && chmod -R g=u /root
CMD [ "/jdtls/bin/jdtls" ]
