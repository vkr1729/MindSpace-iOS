import SwiftUI
import SwiftData

/// Plain-language practice history, course progress, and milestones.
public struct ProgressDashboardView: View {
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var catalogService = CatalogService.shared
    
    @Query(sort: \CompletionEvent.timestamp, order: .reverse) private var completionEvents: [CompletionEvent]
    @Query(sort: \PlaybackResume.updatedAt, order: .reverse) private var resumes: [PlaybackResume]
    @Query private var settingsList: [UserSettings]
    
    @Binding private var path: NavigationPath

    public init(path: Binding<NavigationPath>? = nil) {
        if let path {
            _path = path
        } else {
            _path = .constant(NavigationPath())
        }
    }
    
    private var orbitStats: OrbitStats {
        let passes = settingsList.first?.compassionPassCount ?? 0
        let lastPassDate = settingsList.first?.lastUsedCompassionPassDate
        return OrbitCalculator().calculateStats(
            events: completionEvents,
            existingCompassionPasses: passes,
            lastUsedPassDate: lastPassDate
        )
    }

    private func reconcilePassConsumption() {
        guard let settings = settingsList.first else { return }
        CompassionPassStore.reconcile(
            stats: orbitStats,
            settings: settings,
            modelContext: modelContext
        )
    }
    
    private var inProgressCourses: [(course: CatalogCourse, doneCount: Int)] {
        guard let allCourses = catalogService.manifest?.categories.flatMap({ $0.courses }) else { return [] }
        let completedIDs = Set(completionEvents.filter { $0.isQualifyingMeditation }.map { $0.sessionStableId })
        let resumedCourseNames = Set(resumes.compactMap { $0.courseName })
        
        return allCourses.compactMap { course in
            let done = course.sessions.filter { completedIDs.contains($0.id) }.count
            let isResumed = resumedCourseNames.contains(course.name)
            if done > 0 || isResumed {
                return (course, done)
            }
            return nil
        }
    }
    
    public var body: some View {
        // Derived once per render: each is a full pass over the event log.
        let stats = orbitStats
        let activeCourses = inProgressCourses
        let milestones = OrbitCalculator().getAchievements(
            currentStreak: stats.currentStreak,
            totalSessions: stats.completedSessionsCount
        )
        NavigationStack(path: $path) {
            ZStack {
                MindSpaceTheme.background.ignoresSafeArea()
                
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        // MARK: - Header
                        HStack {
                            Text("Progress")
                                .font(.largeTitle.weight(.bold))
                                .foregroundStyle(MindSpaceTheme.textPrimary)
                            
                            Spacer()
                            
                            NavigationLink(destination: MonthlyHeatmapView(activeDates: stats.activeDates, dailyMinutes: stats.dailyMinutes)) {
                                Image(systemName: "calendar")
                                    .font(.title3)
                                    .foregroundStyle(MindSpaceTheme.secondaryAccent)
                                    .frame(width: 44, height: 44)
                                    .background(MindSpaceTheme.surface)
                                    .clipShape(Circle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                        
                        // MARK: - Top Metric Badges (3 Horizontally)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 12)], spacing: 12) {
                            if settingsList.first?.hideStreak != true {
                                metricBadge(
                                    title: "\(stats.currentStreak) day streak",
                                    subtitle: "\(stats.currentStreak)/\(stats.nextMilestoneDays) days",
                                    icon: "chart.line.uptrend.xyaxis",
                                    iconColor: MindSpaceTheme.completion
                                )
                            }
                            
                            metricBadge(
                                title: "\(stats.totalMindfulMinutes) min",
                                subtitle: "mindful time",
                                icon: "clock.fill",
                                iconColor: MindSpaceTheme.accent
                            )
                            
                            metricBadge(
                                title: "\(stats.completedSessionsCount)",
                                subtitle: "sessions",
                                icon: "checkmark.circle.fill",
                                iconColor: MindSpaceTheme.warning
                            )
                        }
                        .padding(.horizontal, 20)
                        
                        // MARK: - Monthly Activity Heatmap
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Activity")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(MindSpaceTheme.textPrimary)
                                .padding(.horizontal, 20)
                            
                            MonthlyHeatmapView(
                                activeDates: stats.activeDates,
                                dailyMinutes: stats.dailyMinutes
                            )
                            .padding(.horizontal, 20)
                        }
                        
                        // MARK: - Course Progress Section (Only Courses Started / In Progress)
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("Course Progress")
                                    .font(.title3.weight(.bold))
                                    .foregroundStyle(MindSpaceTheme.textPrimary)
                                
                                Spacer()
                                
                                if !activeCourses.isEmpty {
                                    Text("\(activeCourses.count) active")
                                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                                        .foregroundColor(MindSpaceTheme.secondaryAccent)
                                }
                            }
                            .padding(.horizontal, 20)
                            
                            if activeCourses.isEmpty {
                                MindSpaceCard(padding: 20) {
                                    VStack(spacing: 10) {
                                        Image(systemName: "books.vertical")
                                            .font(.title2)
                                            .foregroundStyle(MindSpaceTheme.secondaryAccent)
                                            .frame(width: 48, height: 48)
                                            .background(MindSpaceTheme.elevatedSurface)
                                            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                                            .accessibilityHidden(true)
                                        
                                        Text("No courses in progress yet")
                                            .font(.system(size: 16, weight: .bold, design: .rounded))
                                            .foregroundColor(MindSpaceTheme.textPrimary)
                                        
                                        Text("Explore the Library to begin a course. Active courses will appear here.")
                                            .font(.system(size: 13, weight: .regular, design: .rounded))
                                            .foregroundColor(MindSpaceTheme.textSecondary)
                                            .multilineTextAlignment(.center)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                }
                                .padding(.horizontal, 20)
                            } else {
                                VStack(spacing: 10) {
                                    ForEach(activeCourses, id: \.course.id) { item in
                                        courseProgressRow(course: item.course, doneCount: item.doneCount)
                                    }
                                }
                                .padding(.horizontal, 20)
                            }
                        }
                        
                        // MARK: - Achievements Gallery
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Text("Milestones")
                                    .font(.title3.weight(.bold))
                                    .foregroundStyle(MindSpaceTheme.textPrimary)
                                
                                Spacer()
                                
                                Text("\(milestones.filter { $0.isUnlocked }.count)/\(milestones.count) unlocked")
                                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                                    .foregroundColor(MindSpaceTheme.secondaryAccent)
                            }
                            .padding(.horizontal, 20)
                            
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach(milestones) { achievement in
                                        achievementCard(achievement: achievement)
                                    }
                                }
                                .padding(.horizontal, 20)
                            }
                        }
                        
                        Spacer(minLength: 80)
                    }
                }
            }
            .navigationBarHidden(true)
            .onAppear {
                reconcilePassConsumption()
            }
            .onChange(of: completionEvents) { _, _ in
                reconcilePassConsumption()
            }
        }
    }
    
    // MARK: - Subcomponents
    
    @ViewBuilder
    private func metricBadge(title: String, subtitle: String, icon: String, iconColor: Color) -> some View {
        MindSpaceCard(padding: 12) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(iconColor)
                    .accessibilityHidden(true)
                
                Text(title)
                    .font(.headline)
                    .foregroundStyle(MindSpaceTheme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(MindSpaceTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
        }
    }
    
    @ViewBuilder
    private func courseProgressRow(course: CatalogCourse, doneCount: Int) -> some View {
        NavigationLink(destination: CourseDetailView(course: course)) {
            HStack(spacing: 14) {
                MindSpaceCourseBadge(name: course.name, size: 44)
                
                VStack(alignment: .leading, spacing: 2) {
                    Text(course.name)
                        .font(.system(size: 16, weight: .semibold, design: .rounded))
                        .foregroundColor(MindSpaceTheme.textPrimary)
                    
                    Text("\(doneCount) of \(course.totalSessions) sessions")
                        .font(.system(size: 13, weight: .regular, design: .rounded))
                        .foregroundColor(MindSpaceTheme.textSecondary)
                }
                
                Spacer()
                
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(MindSpaceTheme.textSecondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(MindSpaceTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(MindSpaceTheme.divider, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
    
    @ViewBuilder
    private func achievementCard(achievement: CelestialAchievement) -> some View {
        MindSpaceCard(padding: 14) {
            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(achievement.isUnlocked ? MindSpaceTheme.completion.opacity(0.2) : MindSpaceTheme.divider)
                        .frame(width: 44, height: 44)
                    
                    Image(systemName: achievement.iconName)
                        .font(.system(size: 22))
                        .foregroundColor(achievement.isUnlocked ? MindSpaceTheme.completion : MindSpaceTheme.textDisabled)
                }
                
                Text(achievement.title)
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundColor(MindSpaceTheme.textPrimary)
                
                Text(achievement.description)
                    .font(.system(size: 11, weight: .regular, design: .rounded))
                    .foregroundColor(MindSpaceTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(width: 110)
            }
            .frame(width: 120, height: 130)
        }
    }
    
}
